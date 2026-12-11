"""The existing wire-only assertions against each real coordinator process."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from urllib.parse import urlparse
from uuid import UUID

import httpx
import pytest
import sqlalchemy as sa
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

from helpers import (
    CLIENT_TOKEN,
    WORKER_TOKEN,
    CLIENT,
    WORKER,
    FakeCache,
    backdate_leases,
    batch_text,
    claim_named,
    claim_all,
    complete,
    complete_built,
    expect_batch_state,
    expect_states,
    post_claim,
    result,
    states,
    submit,
)
from test_coordinator import (
    test_claim_leases_once_and_skips_locked_rows as test_claim_leases_once_and_skips_locked_rows,
    test_a_claim_that_gets_an_action_ends_the_leases_its_worker_got_no_answer_for as test_a_claim_that_gets_an_action_ends_the_leases_its_worker_got_no_answer_for,
    test_run_memory_failure_uses_the_existing_profile_hint_and_high_tier as test_run_memory_failure_uses_the_existing_profile_hint_and_high_tier,
    test_priority_precedes_batch_fair_share_and_preserves_equal_priority_turns as test_priority_precedes_batch_fair_share_and_preserves_equal_priority_turns,
    test_normal_build_progresses_while_priority_chain_waits_for_its_parent as test_normal_build_progresses_while_priority_chain_waits_for_its_parent,
    test_priority_builds_rank_like_priority_zero_ones_past_the_cap as test_priority_builds_rank_like_priority_zero_ones_past_the_cap,
    test_queue_reports_priority_subsets_without_double_counting as test_queue_reports_priority_subsets_without_double_counting,
    test_a_copy_with_another_spec_is_claimed_while_the_build_runs_and_not_done_by_it as test_a_copy_with_another_spec_is_claimed_while_the_build_runs_and_not_done_by_it,
    test_a_batch_failed_for_a_missing_blob_names_it_alone as test_a_batch_failed_for_a_missing_blob_names_it_alone,
    test_a_batch_failed_for_resubmission_also_names_what_its_unfinished_actions_found_missing as test_a_batch_failed_for_resubmission_also_names_what_its_unfinished_actions_found_missing,
    test_a_batch_failed_for_resubmission_leaves_out_what_a_failed_action_found_missing as test_a_batch_failed_for_resubmission_leaves_out_what_a_failed_action_found_missing,
    test_a_batch_failed_for_resubmission_names_every_input_missing as test_a_batch_failed_for_resubmission_names_every_input_missing,
    test_a_batch_failed_for_resubmission_names_what_an_action_waiting_on_a_rebuild_found_missing as test_a_batch_failed_for_resubmission_names_what_an_action_waiting_on_a_rebuild_found_missing,
    test_a_batch_failed_for_resubmission_names_what_the_last_attempt_found_missing as test_a_batch_failed_for_resubmission_names_what_the_last_attempt_found_missing,
    test_a_batch_whose_ready_actions_are_all_held_does_not_block_other_batches as test_a_batch_whose_ready_actions_are_all_held_does_not_block_other_batches,
    test_a_declined_claim_leaves_the_last_attempts_record_to_the_retry_rules as test_a_declined_claim_leaves_the_last_attempts_record_to_the_retry_rules,
    test_a_failed_run_without_a_log_gives_its_detail_in_events as test_a_failed_run_without_a_log_gives_its_detail_in_events,
    test_a_failure_without_a_log_keeps_the_log_of_an_earlier_attempt as test_a_failure_without_a_log_keeps_the_log_of_an_earlier_attempt,
    test_a_final_failure_without_a_log_gives_its_detail_in_the_batch_failure as test_a_final_failure_without_a_log_gives_its_detail_in_the_batch_failure,
    test_a_full_high_tier_build_well_under_the_bound_lowers_its_hint_once as test_a_full_high_tier_build_well_under_the_bound_lowers_its_hint_once,
    test_a_held_ready_build_names_the_batch_holding_it_and_when_that_batch_claimed_it as test_a_held_ready_build_names_the_batch_holding_it_and_when_that_batch_claimed_it,
    test_a_hint_already_under_the_bound_is_not_lowered_again as test_a_hint_already_under_the_bound_is_not_lowered_again,
    test_a_key_another_batch_is_building_is_held_then_done_with_it as test_a_key_another_batch_is_building_is_held_then_done_with_it,
    test_a_key_another_batch_s_claim_is_leasing_is_passed_over_for_the_next as test_a_key_another_batch_s_claim_is_leasing_is_passed_over_for_the_next,
    test_a_malformed_phase_timing_is_refused as test_a_malformed_phase_timing_is_refused,
    test_a_new_batch_goes_ahead_of_a_wide_one_holding_workers as test_a_new_batch_goes_ahead_of_a_wide_one_holding_workers,
    test_a_parent_and_its_child_claimed_ahead_finishing_at_once_do_not_deadlock as test_a_parent_and_its_child_claimed_ahead_finishing_at_once_do_not_deadlock,
    test_a_parent_built_again_for_a_missing_input_takes_back_its_other_ready_children as test_a_parent_built_again_for_a_missing_input_takes_back_its_other_ready_children,
    test_a_parent_found_in_the_cache_is_not_asked_about_again_until_an_input_goes_missing as test_a_parent_found_in_the_cache_is_not_asked_about_again_until_an_input_goes_missing,
    test_a_parent_missing_again_once_requeued_costs_the_next_child_no_attempt as test_a_parent_missing_again_once_requeued_costs_the_next_child_no_attempt,
    test_a_parent_whose_blob_expired_is_built_again_once_its_child_cant_restore_it as test_a_parent_whose_blob_expired_is_built_again_once_its_child_cant_restore_it,
    test_a_peak_below_the_hint_writes_nothing as test_a_peak_below_the_hint_writes_nothing,
    test_a_rebuilt_theory_still_missing_fails_the_batch_naming_its_key as test_a_rebuilt_theory_still_missing_fails_the_batch_naming_its_key,
    test_a_report_for_another_action_on_a_revoked_lease_is_refused_and_keeps_the_lease as test_a_report_for_another_action_on_a_revoked_lease_is_refused_and_keeps_the_lease,
    test_a_theory_never_in_the_cache_after_it_built_fails_the_batch_naming_its_key as test_a_theory_never_in_the_cache_after_it_built_fails_the_batch_naming_its_key,
    test_a_waiting_claim_ends_empty_after_its_wait as test_a_waiting_claim_ends_empty_after_its_wait,
    test_a_worker_stopped_by_a_cancel_reports_the_log_of_the_action as test_a_worker_stopped_by_a_cancel_reports_the_log_of_the_action,
    test_an_action_its_worker_could_not_start_is_retried_without_using_an_attempt as test_an_action_its_worker_could_not_start_is_retried_without_using_an_attempt,
    test_an_action_missing_itself_or_its_dependent_is_retried_without_an_edge as test_an_action_missing_itself_or_its_dependent_is_retried_without_an_edge,
    test_an_edge_added_for_a_missing_theory_raises_its_priority as test_an_edge_added_for_a_missing_theory_raises_its_priority,
    test_batch_status_and_events_retain_execution_times_and_worker as test_batch_status_and_events_retain_execution_times_and_worker,
    test_batch_status_shows_each_actions_phase_timings_and_memory_peaks as test_batch_status_shows_each_actions_phase_timings_and_memory_peaks,
    test_cached_targets_submitted_for_execution_still_run_and_return_the_new_log as test_cached_targets_submitted_for_execution_still_run_and_return_the_new_log,
    test_cancel_revokes_leases_and_stops_claims as test_cancel_revokes_leases_and_stops_claims,
    test_child_is_released_only_once_every_parent_key_is_in_the_cache as test_child_is_released_only_once_every_parent_key_is_in_the_cache,
    test_claim_carries_its_batch_heap_limit as test_claim_carries_its_batch_heap_limit,
    test_claim_names_its_batch as test_claim_names_its_batch,
    test_claims_take_the_deepest_then_the_widest_action_of_a_batch_first as test_claims_take_the_deepest_then_the_widest_action_of_a_batch_first,
    test_disk_failure_retries_once as test_disk_failure_retries_once,
    test_empty_batch_is_done as test_empty_batch_is_done,
    test_events_stream_action_states_then_the_batch as test_events_stream_action_states_then_the_batch,
    test_fail_fast_cancels_the_rest as test_fail_fast_cancels_the_rest,
    test_failed_requeued_parent_revokes_running_descendants as test_failed_requeued_parent_revokes_running_descendants,
    test_independent_failures_and_success_finish_before_the_batch_fails as test_independent_failures_and_success_finish_before_the_batch_fails,
    test_infrastructure_failures_retry_up_to_max_attempts as test_infrastructure_failures_retry_up_to_max_attempts,
    test_invalid_priority_is_rejected as test_invalid_priority_is_rejected,
    test_memory_failure_moves_to_the_high_tier_and_retries_up_to_max_attempts as test_memory_failure_moves_to_the_high_tier_and_retries_up_to_max_attempts,
    test_memory_failure_on_the_last_standard_attempt_fails_the_batch as test_memory_failure_on_the_last_standard_attempt_fails_the_batch,
    test_missing_failed_parent_skips_the_action_instead_of_waiting_forever as test_missing_failed_parent_skips_the_action_instead_of_waiting_forever,
    test_missing_parent_in_the_batch_is_requeued as test_missing_parent_in_the_batch_is_requeued,
    test_missing_priority_defaults_to_zero_and_valid_values_are_stored as test_missing_priority_defaults_to_zero_and_valid_values_are_stored,
    test_missing_transitive_dependency_holds_the_child_until_rebuilt as test_missing_transitive_dependency_holds_the_child_until_rebuilt,
    test_one_worker_takes_turns_between_batches as test_one_worker_takes_turns_between_batches,
    test_other_missing_inputs_retry_then_fail_the_batch_for_resubmission as test_other_missing_inputs_retry_then_fail_the_batch_for_resubmission,
    test_parents_of_one_child_finishing_at_once_both_count_for_it as test_parents_of_one_child_finishing_at_once_both_count_for_it,
    test_peak_above_the_standard_tier_places_the_next_batch_high as test_peak_above_the_standard_tier_places_the_next_batch_high,
    test_priority_ranks_before_the_memory_tier_but_not_before_the_action_class as test_priority_ranks_before_the_memory_tier_but_not_before_the_action_class,
    test_reclaim_replaces_worker_and_clears_previous_finish_time as test_reclaim_replaces_worker_and_clears_previous_finish_time,
    test_result_without_an_input_key_is_matched_by_its_spec as test_result_without_an_input_key_is_matched_by_its_spec,
    test_retried_action_waits_for_a_parent_requeued_while_it_ran as test_retried_action_waits_for_a_parent_requeued_while_it_ran,
    test_submit_makes_roots_ready_and_children_wait as test_submit_makes_roots_ready_and_children_wait,
    test_submit_rejects_bad_batches_and_tokens as test_submit_rejects_bad_batches_and_tokens,
    test_submit_rejects_invalid_heap_limit as test_submit_rejects_invalid_heap_limit,
    test_the_last_builds_of_a_batch_finishing_at_once_end_it as test_the_last_builds_of_a_batch_finishing_at_once_end_it,
    test_unavailable_results_past_the_interruption_cap_use_attempts as test_unavailable_results_past_the_interruption_cap_use_attempts,
    test_unknown_token_and_mismatched_result_are_refused as test_unknown_token_and_mismatched_result_are_refused,
)
from test_inline import (
    test_a_final_failures_log_shows_in_status_and_events as test_a_final_failures_log_shows_in_status_and_events,
    test_a_run_batch_with_inline_files_is_refused as test_a_run_batch_with_inline_files_is_refused,
    test_every_claim_of_an_inline_batch_carries_its_files_and_a_plain_batch_none as test_every_claim_of_an_inline_batch_carries_its_files_and_a_plain_batch_none,
    test_the_log_shown_is_the_last_attempts as test_the_log_shown_is_the_last_attempts,
)

from test_load_ahead import (
    test_a_claim_ahead_comes_after_ready_builds_of_its_priority_and_before_those_of_lower_priorities as test_a_claim_ahead_comes_after_ready_builds_of_its_priority_and_before_those_of_lower_priorities,
    test_past_the_priority_cap_a_claim_ahead_no_longer_outranks_a_ready_build as test_past_the_priority_cap_a_claim_ahead_no_longer_outranks_a_ready_build,
    test_a_batch_without_speculative_loading_is_never_claimed_ahead as test_a_batch_without_speculative_loading_is_never_claimed_ahead,
    test_a_child_another_batch_is_building_is_not_claimed_ahead_and_is_done_with_that_build as test_a_child_another_batch_is_building_is_not_claimed_ahead_and_is_done_with_that_build,
    test_a_child_held_by_another_batch_wakes_a_waiting_claim_ahead_once_that_build_fails as test_a_child_held_by_another_batch_wakes_a_waiting_claim_ahead_once_that_build_fails,
    test_a_child_is_claimed_ahead_of_its_running_parent_once_nothing_is_ready as test_a_child_is_claimed_ahead_of_its_running_parent_once_nothing_is_ready,
    test_a_claim_ahead_given_up_frees_its_key_for_another_batch_s_ready_copy_at_once as test_a_claim_ahead_given_up_frees_its_key_for_another_batch_s_ready_copy_at_once,
    test_a_claim_ahead_gives_up_without_an_attempt_and_retries_plain as test_a_claim_ahead_gives_up_without_an_attempt_and_retries_plain,
    test_a_failed_parent_cancels_the_child_claimed_ahead_of_it as test_a_failed_parent_cancels_the_child_claimed_ahead_of_it,
    test_a_locked_claim_ahead_counts_a_parent_s_outline_only_while_it_is_reported as test_a_locked_claim_ahead_counts_a_parent_s_outline_only_while_it_is_reported,
    test_ahead_abandoned_from_a_plain_claim_counts_as_an_internal_failure as test_ahead_abandoned_from_a_plain_claim_counts_as_an_internal_failure,
    test_claims_ahead_go_one_generation_deep_and_follow_a_parent_finishing as test_claims_ahead_go_one_generation_deep_and_follow_a_parent_finishing,
    test_claims_ahead_take_the_deepest_child_first_and_stop_at_the_cap as test_claims_ahead_take_the_deepest_child_first_and_stop_at_the_cap,
    test_input_missing_from_a_claim_ahead_counts_its_attempt_and_makes_it_plain as test_input_missing_from_a_claim_ahead_counts_its_attempt_and_makes_it_plain,
    test_of_claims_ahead_as_deep_the_one_on_outlines_alone_is_taken_first as test_of_claims_ahead_as_deep_the_one_on_outlines_alone_is_taken_first,
    test_speculative_loading_is_checked_at_submit as test_speculative_loading_is_checked_at_submit,
)

from test_scaling import (
    test_a_heartbeat_with_no_body_still_extends_the_lease as test_a_heartbeat_with_no_body_still_extends_the_lease,
    test_a_malformed_host_report_is_refused as test_a_malformed_host_report_is_refused,
    test_a_negative_phase_report_is_refused as test_a_negative_phase_report_is_refused,
    test_also_claim_takes_the_other_tier_only_when_its_own_has_nothing as test_also_claim_takes_the_other_tier_only_when_its_own_has_nothing,
    test_worker_count_must_fit_the_database_integer_over_http as test_worker_count_must_fit_the_database_integer_over_http,
)

from test_membership import (
    test_discovery_token_cannot_use_client_or_worker_routes as test_discovery_token_cannot_use_client_or_worker_routes,
)

from test_locality import (
    test_a_batch_of_a_higher_priority_is_never_passed_over as test_a_batch_of_a_higher_priority_is_never_passed_over,
    test_a_claim_takes_the_batch_whose_dependency_context_its_host_holds as test_a_claim_takes_the_batch_whose_dependency_context_its_host_holds,
    test_a_batch_is_passed_over_for_locality_at_most_the_window as test_a_batch_is_passed_over_for_locality_at_most_the_window,
    test_a_batch_naming_a_malformed_checkout_is_refused as test_a_batch_naming_a_malformed_checkout_is_refused,
)

from test_records import (
    test_report_counts_a_peer_completion_separately as test_report_counts_a_peer_completion_separately,
)

from test_coordinator import (
    test_a_capped_priority_build_of_the_high_tier_ranks_like_the_others as test_a_capped_priority_build_of_the_high_tier_ranks_like_the_others,
    test_a_held_build_leaves_the_idle_run_fallback_to_a_ready_run as test_a_held_build_leaves_the_idle_run_fallback_to_a_ready_run,
    test_a_priority_build_ending_frees_its_cap_slot as test_a_priority_build_ending_frees_its_cap_slot,
    test_a_submission_repeated_under_its_id_answers_with_the_batch_stored_first as test_a_submission_repeated_under_its_id_answers_with_the_batch_stored_first,
    test_final_run_failure_is_independent_and_visible_in_events as test_final_run_failure_is_independent_and_visible_in_events,
    test_priority_work_takes_every_slot_when_no_priority_zero_build_is_ready as test_priority_work_takes_every_slot_when_no_priority_zero_build_is_ready,
    test_run_claims_go_past_the_floor_to_the_cap_and_take_a_freed_slot as test_run_claims_go_past_the_floor_to_the_cap_and_take_a_freed_slot,
    test_run_claims_read_again_once_a_none_is_older_than_the_ranking_ttl as test_run_claims_read_again_once_a_none_is_older_than_the_ranking_ttl,
    test_run_floor_precedes_builds_then_keeps_the_idle_run_fallback as test_run_floor_precedes_builds_then_keeps_the_idle_run_fallback,
    test_run_floor_precheck_keeps_build_claims_off_the_admission_lock as test_run_floor_precheck_keeps_build_claims_off_the_admission_lock,
    test_run_slots_span_batches_and_free_on_completion as test_run_slots_span_batches_and_free_on_completion,
    test_zero_run_slots_pauses_runs_and_keeps_builds_claimable as test_zero_run_slots_pauses_runs_and_keeps_builds_claimable,
)
from test_load_ahead import (
    test_a_child_another_batch_s_claim_is_leasing_is_passed_over_for_the_next_one_ahead as test_a_child_another_batch_s_claim_is_leasing_is_passed_over_for_the_next_one_ahead,
    test_a_claim_ahead_given_up_wakes_a_claim_waiting_for_its_slot_of_the_cap as test_a_claim_ahead_given_up_wakes_a_claim_waiting_for_its_slot_of_the_cap,
    test_a_claim_ahead_on_outlines_alone_counts_as_a_build_of_its_batch_in_the_ranking_claims_share as test_a_claim_ahead_on_outlines_alone_counts_as_a_build_of_its_batch_in_the_ranking_claims_share,
    test_a_claim_ahead_past_an_outline_makes_its_children_candidates_at_once as test_a_claim_ahead_past_an_outline_makes_its_children_candidates_at_once,
    test_a_claim_ahead_with_a_deeper_chain_than_its_batch_s_ready_builds_comes_before_them as test_a_claim_ahead_with_a_deeper_chain_than_its_batch_s_ready_builds_comes_before_them,
    test_a_parent_claimed_makes_its_child_a_candidate_from_the_next_read_of_the_candidates as test_a_parent_claimed_makes_its_child_a_candidate_from_the_next_read_of_the_candidates,
    test_builds_of_a_batch_that_loads_ahead_are_claimed_pipelined_unless_the_setting_is_off as test_builds_of_a_batch_that_loads_ahead_are_claimed_pipelined_unless_the_setting_is_off,
    test_concurrent_claims_ahead_take_the_last_priority_cap_slot_once as test_concurrent_claims_ahead_take_the_last_priority_cap_slot_once,
)
from test_scaling import (
    test_queue_reports_the_burst_worker_cap as test_queue_reports_the_burst_worker_cap,
)
from test_records import (
    test_a_lease_end_commits_while_the_other_leases_batch_is_locked as test_a_lease_end_commits_while_the_other_leases_batch_is_locked,
)


from remote_exec.auth import cache_discovery_token

from .conftest import blocked_count, wait_for_blocked_backend


async def test_batch_class_defaults_to_build_and_rejects_unknown_classes(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    await submit(http, ["a"])
    await submit(http, ["b"], **{"class": "run"})
    async with remote_exec_engine.connect() as connection:
        rows = await connection.execute(sa.text("SELECT theory, class FROM actions ORDER BY theory"))
        assert list(rows) == [("pkg:a", "build"), ("pkg:b", "run")]
    response = await http.post("/v1/batches?class=other", content=batch_text(["c"]), headers=CLIENT)
    assert response.status_code == 422


async def test_run_batches_reject_dependency_edges_before_storing_actions(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    response = await http.post("/v1/batches?class=run", content=batch_text(["a", "b"], [("b", "a")]), headers=CLIENT)
    assert response.status_code == 400
    assert "dependency edges are not allowed" in response.json()["detail"]
    async with remote_exec_engine.connect() as connection:
        assert await connection.scalar(sa.text("SELECT count(*) FROM batches")) == 0
    await submit(http, ["a", "b"], [("b", "a")])


async def test_builds_beat_older_runs_across_all_accepted_tiers(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    await submit(http, ["run"], **{"class": "run"})
    async with remote_exec_engine.begin() as connection:
        await connection.execute(sa.text("UPDATE actions SET tier = 'high'"))
    await submit(http, ["build"])
    body = {"tier": "high", "also_claim": ["standard"], "worker": "w"}
    assert (await post_claim(http, body)).json()["theory"] == "pkg:build"
    body["worker"] = "w2"
    assert (await post_claim(http, body)).json()["theory"] == "pkg:run"


async def test_a_worker_can_renew_a_live_lease_and_cancel_revokes_it(http: httpx.AsyncClient) -> None:
    batch = await submit(http, ["a", "b"], [("b", "a")])
    claim = await post_claim(http, {"worker": "worker-one", "tier": "standard"})
    assert claim.status_code == 200 and claim.json()["theory"] == "pkg:a", claim.text
    token = claim.json()["attempt_token"]
    assert (await post_claim(http, {"worker": "other", "tier": "standard"})).status_code == 204
    renewed = await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)
    assert renewed.status_code == 200 and renewed.json() == {"lease_s": 60}
    assert await states(http, batch) == {"a": "running", "b": "waiting"}
    assert (await http.post(f"/v1/batches/{batch}/cancel", headers=CLIENT)).status_code == 200
    assert (await http.post(f"/v1/work/{token}/heartbeat", headers=WORKER)).status_code == 409


@asynccontextmanager
async def hold_grant(engine: AsyncEngine) -> AsyncIterator[AsyncConnection]:
    async with engine.begin() as conn:
        await conn.execute(
            sa.text("""
            CREATE FUNCTION hold_attempt_insert() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM pg_advisory_xact_lock(8422);
                RETURN NEW;
            END
            $$;
        """)
        )
        await conn.execute(
            sa.text("""
            CREATE TRIGGER hold_attempt_insert BEFORE INSERT ON attempts
                FOR EACH ROW EXECUTE FUNCTION hold_attempt_insert();
        """)
        )
    try:
        async with engine.begin() as conn:
            await conn.execute(sa.text("SELECT pg_advisory_xact_lock(8422)"))
            yield conn
    finally:
        async with engine.begin() as conn:
            await conn.execute(sa.text("DROP TRIGGER hold_attempt_insert ON attempts"))
            await conn.execute(sa.text("DROP FUNCTION hold_attempt_insert()"))


async def test_concurrent_claims_ahead_use_one_blocked_backend_and_two_slots(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    children = [f"c{index}" for index in range(12)]
    batch = UUID(await submit(http, ["p", *children], [(child, "p") for child in children], speculative_loading="2"))
    await claim_named(http, "p")
    batches = sa.table("batches", sa.column("id"))
    async with asyncio.TaskGroup() as group:
        async with remote_exec_engine.begin() as hold:
            await hold.execute(sa.select(batches.c.id).where(batches.c.id == batch).with_for_update())
            claims = [
                group.create_task(post_claim(http, {"tier": "standard", "worker": f"candidate-{index}", "ahead": True}))
                for index in range(len(children))
            ]
            await wait_for_blocked_backend(hold)
            for _ in range(10):
                assert await blocked_count(hold) == 1
                await asyncio.sleep(0.01)
    assert sorted(claim.result().status_code for claim in claims) == [200, 200] + [204] * 10
    actions = sa.table("actions", sa.column("batch_id"), sa.column("state"), sa.column("ahead"))
    async with remote_exec_engine.connect() as conn:
        assert (
            await conn.scalar(
                sa.select(sa.func.count())
                .select_from(actions)
                .where(
                    actions.c.batch_id == batch,
                    actions.c.state == "running",
                    actions.c.ahead == "ahead",
                )
            )
            == 2
        )


async def test_disconnect_while_grant_is_committing_returns_lease(
    remote_exec_engine: AsyncEngine, http: httpx.AsyncClient
) -> None:
    batch = await submit(http, ["disconnected"])
    address = urlparse(str(http.base_url))
    assert address.hostname is not None and address.port is not None
    async with hold_grant(remote_exec_engine) as lock:
        _reader, writer = await asyncio.open_connection(address.hostname, address.port)
        body = b'{"tier":"standard","worker":"disconnected"}'
        try:
            writer.write(
                b"POST /v1/work/claim HTTP/1.1\r\nHost: localhost\r\n"
                + f"Authorization: {WORKER['Authorization']}\r\n".encode()
                + b"Content-Type: application/json\r\n"
                + f"Content-Length: {len(body)}\r\n\r\n".encode()
                + body
            )
            await writer.drain()
            await wait_for_blocked_backend(lock)
        finally:
            writer.transport.abort()
            await writer.wait_closed()
    await assert_returned(remote_exec_engine, http, UUID(batch))


async def assert_returned(engine: AsyncEngine, http: httpx.AsyncClient, batch: UUID) -> None:
    async with engine.connect() as conn, asyncio.timeout(4):
        while True:
            end = (
                await conn.execute(
                    sa.text(
                        "SELECT outcome, counted, left_state FROM attempts WHERE worker = 'disconnected' AND ended_at IS NOT NULL"
                    )
                )
            ).one_or_none()
            if end is not None:
                break
            await asyncio.sleep(0.01)
        assert tuple(end) == ("give_back", "none", "waiting")
        assert await conn.scalar(sa.text("SELECT count(*) FROM leases WHERE worker = 'disconnected'")) == 0
        while await states(http, str(batch)) != {"disconnected": "ready"}:
            await asyncio.sleep(0.01)
        assert await conn.scalar(sa.text("SELECT attempts FROM actions WHERE batch_id = :batch"), {"batch": batch}) == 0


async def test_expired_lease_is_returned_by_the_sweep(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine, cache: FakeCache
) -> None:
    batch = await submit(http, ["a"])
    old = await claim_named(http, "a")
    batches = sa.table("batches", sa.column("id"))
    async with remote_exec_engine.begin() as hold:
        await hold.execute(sa.select(batches.c.id).where(batches.c.id == UUID(batch)).with_for_update())
        await backdate_leases(remote_exec_engine)
        assert (await http.post(f"/v1/work/{old}/heartbeat", headers=WORKER)).status_code == 409
        assert (await post_claim(http, {"tier": "standard", "worker": "while-sweep-is-blocked"})).status_code == 204
    new = await claim_named(http, "a")
    assert new != old
    assert (await complete(http, old, result("a", "built"))).status_code == 409
    assert (await http.post(f"/v1/work/{new}/heartbeat", headers=WORKER)).status_code == 200
    await complete_built(http, cache, new, "a")
    await expect_batch_state(http, batch, "done")


async def test_three_expiries_end_the_batch_and_keep_the_worker_names(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    batch = await submit(http, ["a"])
    for number in range(1, 4):
        await claim_named(http, "a", worker=f"w{number}")
        await backdate_leases(remote_exec_engine)
        if number < 3:
            await expect_states(http, batch, {"a": "ready"})
    status = await expect_batch_state(http, batch, "failed")
    assert status["failure"] == "pkg:a: lease expired 3 times: w1, w2, w3"
    [action] = status["actions"]
    assert (action["last_failure"], action["failure_detail"]) == ("lease expired 3 times", "w1, w2, w3")


async def test_a_report_with_an_expired_lease_s_token_naming_another_running_action_is_refused(
    http: httpx.AsyncClient, remote_exec_engine: AsyncEngine
) -> None:
    batch_id = await submit(http, ["a", "b"])
    tokens = await claim_all(http, 2)
    await backdate_leases(remote_exec_engine, "a")
    await expect_states(http, batch_id, {"a": "ready", "b": "running"})

    assert (await complete(http, tokens["a"], result("b", "built"))).status_code == 409
    assert await states(http, batch_id) == {"a": "ready", "b": "running"}
    assert (await http.post(f"/v1/work/{tokens['b']}/heartbeat", headers=WORKER)).status_code == 200


@pytest.mark.parametrize(
    "coordinator_overrides",
    [{"cache_url": "http://user:example@127.0.0.1:1,http://127.0.0.1:2"}],
    indirect=True,
)
async def test_members_endpoint_auth_and_no_credentials(http: httpx.AsyncClient) -> None:
    for token in (None, "wrong", cache_discovery_token("wrong-worker"), cache_discovery_token(CLIENT_TOKEN)):
        response = await http.get("/v1/cache/members", headers={"Authorization": f"Bearer {token}"})
        assert response.status_code == 401, response.text
    for token in (CLIENT_TOKEN, WORKER_TOKEN, cache_discovery_token(WORKER_TOKEN)):
        response = await http.get("/v1/cache/members", headers={"Authorization": f"Bearer {token}"})
        assert response.status_code == 200, response.text
        assert response.text == "holbuild-cache-members-v1\nhttp://127.0.0.1:1\nhttp://127.0.0.1:2\n"
        assert response.headers["cache-control"] == "no-store"
