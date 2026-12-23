"""Database operations for calls and their retained frames."""

import sqlalchemy as sa
from sqlalchemy.dialects.postgresql import JSONB

from . import records as r
from .locality import EDIT_LOCALITY_PREFIX

__all__ = [
    "ACTION",
    "ACTIVE",
    "APPEND_FRAME",
    "ATTEMPT_EXISTS",
    "BATCH_END",
    "BUILD_PAGE",
    "BUILD_FRAME_CURSOR",
    "LOCK_BUILD_SCAN_BATCH",
    "LOCK_BUILD_SCAN_ATTEMPT",
    "STORE_BUILD_SCAN",
    "CALLS_READY",
    "CARRIER_END",
    "CHANNEL",
    "COLLECTED",
    "COLLECT_FRAMES",
    "COUNT_OPEN",
    "CREATE_CARRIER",
    "CREATE_EDIT_BUILD",
    "DROP_EDIT_BUILD",
    "DROP_REQUEST",
    "FIND_ANCHOR",
    "FIND_EDIT_ANCHOR",
    "FIND_EDIT_SEED",
    "FIND_EDIT_PREDECESSOR",
    "EDIT_METRICS",
    "END_EDIT_BUILD",
    "FRAME_CURSOR",
    "GRANT_CHANNEL",
    "LAST_CLAIM",
    "LEASE_END",
    "LEASE_CURRENT",
    "LISTENER_READY",
    "LOCK_CALL",
    "MARK_COLLECTED",
    "METRICS",
    "NOTIFY",
    "NOTIFY_READY",
    "OTHER_LISTENER",
    "ORPHANED_LEASES",
    "OVERDUE_PENDING",
    "PAGE",
    "PINS",
    "PUT_REQUEST",
    "READ_CALL",
    "READ_CALL_ATTEMPTS",
    "READ_REQUEST",
    "READY_CHANNEL",
    "PRODUCER_WAITERS",
    "PROOF_CLAIM",
    "REQUEUE",
    "REGISTER_EDIT_LEASE",
    "RESULT_COUNT",
    "SET_CONTROL",
    "STORE_SOURCE",
    "WORK_COUNTS",
    "TIER",
]

ACTION = r.CALL_ACTION
ACTIVE = r.CALL_BATCH_MARK
COLLECTED = "call-collected"
CHANNEL = "holbuild_call_results"
READY_CHANNEL = "holbuild_call_ready"
GRANT_CHANNEL = "holbuild_call_granted"
PAGE_SIZE = 16
TIER = "standard"

_id = sa.bindparam("call_id", type_=r.uuid)
_token = sa.bindparam("token", type_=r.uuid)
_seq = sa.bindparam("seq", type_=r.integer)
_cursor = sa.bindparam("cursor", type_=r.number)

_call_id = sa.column("call_id", r.uuid)
_attempt = sa.column("attempt_token", r.uuid)
_sequence = sa.column("seq", r.integer)
_position = sa.column("cursor", r.number)
_frame = sa.column("content", sa.LargeBinary())
_results = sa.table("call_results", _call_id, _attempt, _sequence, _position, _frame)

_control = r.action_display_timings
_pending = sa.cast(sa.func.jsonb_extract_path_text(_control, "pending"), r.boolean)
_blocked = sa.func.coalesce(sa.cast(sa.func.jsonb_extract_path_text(_control, "producer_wait"), r.boolean), False)
_target = sa.func.jsonb_extract_path_text(_control, "target", type_=r.string)
_probe_source = sa.cast(sa.func.jsonb_extract_path_text(_control, "probe_source"), r.uuid)
_source_batch = r.batches.alias("probe_source_batch")
_source_carrier = r.actions.alias("probe_source_carrier")
_source_control = r.alias_column(_source_carrier, r.action_display_timings)
_probe_wait = sa.case(
    (_probe_source.is_(None) | (sa.func.jsonb_extract_path_text(_control, "point_ready") == "true"), False),
    else_=sa.select(1)
    .select_from(
        _source_batch.join(
            _source_carrier,
            (r.alias_column(_source_carrier, r.action_batch) == r.alias_column(_source_batch, r.batch_id))
            & (r.alias_column(_source_carrier, r.action_key) == r.EDIT_CALL_ACTION),
        )
    )
    .where(
        r.alias_column(_source_batch, r.batch_id) == _probe_source,
        r.alias_column(_source_batch, r.batch_state) == "running",
        sa.func.jsonb_extract_path_text(_source_control, "probes_ready").is_distinct_from("true"),
    )
    .correlate(r.actions)
    .exists(),
)
_runnable = _pending & ~_blocked & ~_probe_wait
_outcome = sa.func.jsonb_extract_path_text(_control, "outcome", type_=r.string)
_off_host = sa.cast(sa.func.jsonb_extract_path_text(_control, "off_host"), r.boolean)
_control_write = sa.cast(sa.bindparam("control", type_=r.string), JSONB())
_call = r.batches.join(r.actions, (r.action_batch == r.batch_id) & r.action_key.in_(r.CALL_ACTIONS))
_is_call = r.batch_mark.in_((ACTIVE, COLLECTED))
_call_columns = (
    r.batch_id.label("call_id"),
    r.batch_state.label("state"),
    r.batch_mark.label("mark"),
    r.action_ready.label("ready_at"),
    r.batch_created.label("created_at"),
    r.action_spec.label("request_sha"),
    _control.label("control"),
)
_call_read = sa.select(*_call_columns).select_from(_call).where(r.batch_id == _id, _is_call)

READ_CALL = _call_read
READ_CALL_ATTEMPTS = (
    sa.select(r.attempt_token, r.attempt_host, r.attempt_outcome, r.attempt_leased, r.attempt_expired, r.attempt_end)
    .where(r.attempt_batch == _id)
    .order_by(r.attempt_leased, r.attempt_token)
)
LOCK_CALL = sa.select(r.batch_id).where(r.batch_id == _id, _is_call).with_for_update(of=r.batches, key_share=True)
_home = _target == sa.bindparam("host", type_=r.string)
_rank = sa.case((_home, 0), else_=1)
_refused = sa.cast(sa.func.jsonb_extract_path_text(_control, "refused"), r.boolean)
_released = sa.cast(sa.func.jsonb_extract_path_text(_control, "released"), r.boolean)
_open = _probe_source.is_(None) & (
    _target.is_(None) | _refused | _released | (r.action_ready <= sa.bindparam("hold_cutoff", type_=r.ts))
)
_active = (r.batch_state == sa.literal("running", literal_execute=True)) & (r.batch_mark == ACTIVE)
# Each active call batch has at most one proof carrier.
COUNT_OPEN = (
    sa.select(sa.func.count())
    .select_from(r.batches)
    .where(
        _active,
        sa.select(sa.literal(True))
        .select_from(r.actions)
        .where(r.action_batch == r.batch_id, r.action_key == ACTION, _runnable, _open)
        .correlate(r.batches)
        .scalar_subquery()
        .is_(True),
    )
)
PRODUCER_WAITERS = sa.select(r.batch_id).select_from(_call).where(_active, _pending, _blocked)
_ready_key = (_rank, r.action_ready, r.batch_id)
CALLS_READY = (
    sa.select(
        _rank.label("rank"),
        r.action_ready.label("ready_at"),
        r.batch_id.label("call_id"),
        sa.case((_home, sa.null()), else_=_control).label("control"),
    )
    .select_from(_call)
    .where(
        _active,
        _runnable,
        _probe_source.is_(None) | _home,
        (r.action_key == ACTION) | _home,
        sa.bindparam("accept_edits", type_=sa.Boolean()) | (r.action_key == ACTION),
        sa.bindparam("accept_goal_differences", type_=sa.Boolean())
        | sa.func.jsonb_extract_path_text(_control, "goal_differences").is_distinct_from("true"),
        ~sa.bindparam("checks_only", type_=r.boolean) | (_home & ((r.action_key != ACTION) | ~_refused)),
        sa.tuple_(*_ready_key)
        > sa.tuple_(
            sa.bindparam("rank", type_=r.integer),
            sa.bindparam("ready_at", type_=r.ts),
            _id,
        ),
    )
    .order_by(*_ready_key)
    .limit(32)
)
_latest = sa.cast(sa.func.jsonb_extract_path_text(_control, "latest"), r.uuid)
ORPHANED_LEASES = (
    sa.select(r.batch_id.label("batch_id"), _latest.label("attempt_token"))
    .select_from(_call)
    .where(
        _active,
        ~_pending,
        _latest.is_not(None),
        ~sa.select(r.lease_token).where(r.lease_token == _latest).exists(),
    )
)
OVERDUE_PENDING = (
    sa.select(r.batch_id)
    .select_from(_call)
    .where(
        _active,
        _pending,
        ((r.action_key != ACTION) & (r.action_ready <= sa.func.now() - sa.bindparam("edit_age", type_=sa.Interval())))
        | ((r.action_key == ACTION) & (r.batch_created < sa.func.now() - sa.bindparam("age", type_=sa.Interval())))
        | (
            _probe_source.is_not(None)
            & (r.batch_created < sa.func.now() - sa.bindparam("probe_age", type_=sa.Interval()))
        ),
    )
)
WORK_COUNTS = (
    sa.select(
        sa.func.count().filter(_runnable).label("ready"),
        sa.func.count(r.lease_token).filter(r.lease_key.in_(r.CALL_ACTIONS)).label("running"),
    )
    .select_from(_call.outerjoin(r.leases, (r.lease_token == _latest) & (r.lease_expiry > sa.func.now())))
    .where(_active)
)
# Keep provenance by lease even when another attempt replaces the displayed log.
_source = sa.cast(sa.bindparam("source", type_=r.string), JSONB())
_source_record = _control[sa.cast(_token, r.string)]
_attempt_action = r.attempts.join(
    r.actions, (r.action_batch == r.attempt_batch) & (r.action_key == r.attempt_key)
).join(r.batches, r.batch_id == r.attempt_batch)
_build_anchor = (
    sa.select(
        r.attempt_host.label("host"),
        r.attempt_spec.label("spec"),
        r.batches.c.max_heap_mb,
        r.batch_checkout,
        sa.func.jsonb_extract_path_text(_source_record, "file", type_=r.string).label("previous_source"),
    )
    .select_from(_attempt_action)
    .where(
        r.attempt_token == _token,
        r.attempt_key == sa.bindparam("action", type_=r.string),
        r.attempt_class == "build",
    )
)
_scan = sa.bindparam("scan", type_=r.boolean)
_checkout = sa.bindparam("checkout", type_=r.string)
_reference = sa.bindparam("point", type_=r.string) + "." + sa.bindparam("generation", type_=r.string)
_edit_theory = r.action_theory == sa.bindparam("theory", type_=r.string)
FIND_EDIT_SEED = _build_anchor.where(
    _edit_theory, sa.func.jsonb_extract_path_text(_source_record, "file", type_=r.string).is_not(None)
)
_EDIT_RESULT = _control["edit_receipt"]
_edited_file = sa.func.jsonb_extract_path_text(_EDIT_RESULT, "file", type_=r.string)
_edit_seed = _control["edit_seed"]
_edit_publication = _control["publication"]
_edit_verdict = sa.func.jsonb_extract_path_text(_EDIT_RESULT, "verdict")
_failed_edit = _edit_verdict == "failed"
_edit_spec = sa.func.jsonb_extract_path_text(_control["edit_build"], "spec_sha256", type_=r.string)
_edit_checkout = sa.func.jsonb_extract_path_text(_edit_seed, "checkout", type_=r.string)
_new_attempt = r.attempts.alias("newer_edit")
_new_carrier = r.actions.alias("newer_edit_carrier")
_new_batch = r.batches.alias("newer_edit_batch")
_new_control = r.alias_column(_new_carrier, r.action_display_timings)
_new_leased = r.alias_column(_new_attempt, r.attempt_leased)
_new_created = r.alias_column(_new_batch, r.batch_created)
_new_token = r.alias_column(_new_attempt, r.attempt_token)
_new_id = r.alias_column(_new_batch, r.batch_id)
_superseded_edit = (
    sa.select(1)
    .select_from(
        _new_attempt.join(
            _new_carrier,
            (r.alias_column(_new_carrier, r.action_batch) == r.alias_column(_new_attempt, r.attempt_batch))
            & (r.alias_column(_new_carrier, r.action_key) == r.EDIT_CALL_ACTION),
        ).join(_new_batch, _new_id == r.alias_column(_new_attempt, r.attempt_batch))
    )
    .where(
        r.alias_column(_new_attempt, r.attempt_locality)
        == sa.case((_is_call, r.attempt_locality), else_=sa.literal(EDIT_LOCALITY_PREFIX) + r.attempt_locality),
        _new_leased >= r.batch_created,
        _new_id != r.batch_id,
        sa.tuple_(_new_created, _new_leased) > sa.tuple_(r.batch_created, r.attempt_leased),
        sa.cast(sa.func.jsonb_extract_path_text(_new_control, "latest"), r.uuid) == _new_token,
        sa.func.jsonb_extract_path_text(_new_control, "edit_receipt", "verdict").in_(("passed", "failed")),
    )
    .correlate(r.attempts, r.batches)
    .exists()
)
_superseded_build = (
    sa.select(1)
    .select_from(_new_attempt.join(_new_batch, _new_id == r.alias_column(_new_attempt, r.attempt_batch)))
    .where(
        r.alias_column(_new_attempt, r.attempt_locality)
        == sa.case(
            (_is_call, sa.func.substr(r.attempt_locality, len(EDIT_LOCALITY_PREFIX) + 1)),
            else_=r.attempt_locality,
        ),
        r.alias_column(_new_attempt, r.attempt_class) == "build",
        _new_leased >= r.batch_created,
        sa.tuple_(_new_created, _new_leased) > sa.tuple_(r.batch_created, r.attempt_leased),
    )
    .correlate(r.attempts, r.batches)
    .exists()
)
_peer_action = r.actions.alias("completed_peer_action")
_peer_batch = r.batches.alias("completed_peer_batch")
_peer_created = r.alias_column(_peer_batch, r.batch_created)
_peer_matches = (
    sa.select(sa.true())
    .select_from(
        _peer_batch.join(
            _peer_action,
            r.alias_column(_peer_action, r.action_batch) == r.alias_column(_peer_batch, r.batch_id),
        )
    )
    .where(
        r.alias_column(_peer_batch, r.batch_id) == r.event_batch,
        r.alias_column(_peer_action, r.action_key) == r.action_events.c.action_key,
        _peer_created >= r.batch_created,
        sa.tuple_(_peer_created, r.event_at) > sa.tuple_(r.batch_created, r.attempt_leased),
        r.alias_column(_peer_batch, r.batch_checkout) == _checkout,
        r.alias_column(_peer_action, r.action_class) == "build",
        r.alias_column(_peer_action, r.action_theory) == r.action_theory,
    )
    .correlate(r.action_events, r.actions, r.attempts, r.batches)
    .scalar_subquery()
)
# Read the recent peer events by time before looking up their batch and action by primary key.
_superseded_by_peer = (
    sa.select(1)
    .select_from(r.action_events)
    .where(
        r.event_kind == sa.literal("finished_by_peer", r.string, literal_execute=True),
        r.event_at >= r.batch_created,
        _peer_matches,
    )
    .correlate(r.actions, r.attempts, r.batches)
    .exists()
)
# Retain progress by attempt without changing the ordinary proof receipt.
_build_scan_key = sa.cast(_token, r.string) + "/scan"
_build_scan = _control[_build_scan_key]
_build_point_ready = sa.func.coalesce(sa.func.jsonb_exists(_build_scan["ready"], _reference), False)
_build_attempt_live = sa.select(r.lease_token).where(r.lease_token == _token, r.lease_expiry > sa.func.now()).exists()
_build_attempt_failed = r.attempt_outcome.in_(("proof", "tactic-timeout"))
_build_scan_valid = sa.and_(
    _build_scan["source"] == _source,
    r.batch_checkout == _checkout,
    r.attempt_host.is_not(None),
    (_build_attempt_live & (r.batch_state == "running")) | _build_attempt_failed,
    ~_superseded_edit,
    ~_superseded_build,
    ~_superseded_by_peer,
)
FIND_ANCHOR = _build_anchor.add_columns(
    sa.case((_build_point_ready, r.batch_id)).label("probe_source"),
    _build_point_ready.label("point_ready"),
).where(
    sa.case(
        (_build_point_ready, _build_scan_valid),
        else_=~_scan & (_source_record == _source),
    ),
)

LOCK_BUILD_SCAN_BATCH = (
    sa.select(r.batch_id)
    .where(
        r.batch_id == _id,
        r.batch_state == "running",
        r.batch_mark.is_distinct_from(ACTIVE),
        r.batch_mark.is_distinct_from(COLLECTED),
    )
    .with_for_update(of=r.batches, key_share=True)
)
# Keep the action lookup keyed even when the planner underestimates running actions.
_scan_action = (
    sa.select(_build_scan["source"].label("source"), r.action_state)
    .where(r.action_batch == r.attempt_batch, r.action_key == r.attempt_key)
    .correlate(r.attempts)
    .offset(0)
    .lateral()
)
LOCK_BUILD_SCAN_ATTEMPT = (
    sa.select(r.attempt_key, _scan_action.c.source)
    .select_from(r.leases.join(r.attempts, r.attempt_token == r.lease_token).join(_scan_action, sa.true()))
    .where(
        r.lease_batch == _id,
        r.lease_token == _token,
        r.lease_expiry > sa.func.now(),
        r.attempt_class == "build",
        _scan_action.c.state == "running",
    )
    .with_for_update(of=r.leases)
)
STORE_BUILD_SCAN = (
    r.actions.update()
    .where(r.action_batch == _id, r.action_key == sa.bindparam("action", type_=r.string))
    .values(
        display_timings=sa.func.coalesce(_control, sa.func.jsonb_build_object()).op("||")(
            sa.func.jsonb_build_object(
                _build_scan_key,
                sa.func.jsonb_build_object(
                    "source",
                    _source,
                    "ready",
                    sa.func.coalesce(_build_scan["ready"], sa.cast(sa.literal("[]"), JSONB())).op("||")(
                        sa.cast(sa.bindparam("ready", type_=r.string), JSONB())
                    ),
                ),
            )
        )
    )
)

_edit_scan = _control["edit_scan"]
_point_ready = sa.func.coalesce(sa.func.jsonb_exists(_edit_scan["ready"], _reference), False)
_edit_action = sa.bindparam("action", type_=r.string)
_file = sa.func.jsonb_extract_path_text(_source, "file")
_deps = sa.func.jsonb_extract_path_text(_source, "deps")
_scan_anchor = sa.and_(
    _edit_checkout == _checkout,
    sa.func.jsonb_extract_path_text(_edit_scan, "file") == _file,
    sa.func.jsonb_extract_path_text(_edit_scan, "deps") == _deps,
    sa.func.jsonb_extract_path_text(_control["edit_build"], "input_key") == _edit_action,
    _failed_edit
    | (
        _edit_verdict.is_(None)
        & (r.batch_state == "running")
        & ~_pending
        & (sa.func.jsonb_extract_path_text(_control, "cancel_requested").is_distinct_from("true"))
    ),
    ~_superseded_edit,
    sa.case((_scan, ~_superseded_build & ~_superseded_by_peer), else_=True),
)
_verdict_anchor = sa.and_(
    ~_scan,
    _edited_file == _file,
    sa.or_(
        sa.and_(
            sa.func.jsonb_extract_path_text(_edit_publication, "status") == "ready",
            sa.func.jsonb_extract_path_text(_edit_publication, "action") == _edit_action,
            sa.func.jsonb_extract_path_text(_edit_publication, "proof_deps") == _deps,
        ),
        sa.and_(
            _failed_edit,
            sa.func.jsonb_extract_path_text(_EDIT_RESULT, "action") == _edit_action,
            sa.func.jsonb_extract_path_text(_EDIT_RESULT, "proof_deps") == _deps,
            _edit_checkout == _checkout,
            ~_superseded_edit,
        ),
    ),
)
FIND_EDIT_ANCHOR = (
    sa.select(
        r.attempt_host.label("host"),
        _edit_spec.label("spec"),
        sa.cast(sa.func.jsonb_extract_path_text(_edit_seed, "max_heap_mb"), sa.Integer()).label("max_heap_mb"),
        _edit_checkout.label("checkout"),
        _edited_file.label("previous_source"),
        sa.case((_point_ready | _failed_edit, r.batch_id)).label("probe_source"),
        _point_ready.label("point_ready"),
        sa.case(
            (_point_ready, "ready"),
            (~_failed_edit, None),
            (sa.func.jsonb_extract_path_text(_control, "probes_ready") == "true", "ready"),
            (r.batch_state == "running", "pending"),
            else_="failed",
        ).label("probe_status"),
    )
    .select_from(_attempt_action)
    .where(
        _is_call,
        r.attempt_token == _token,
        r.action_key == r.EDIT_CALL_ACTION,
        _latest == _token,
        _edit_spec.is_not(None),
        sa.case((_point_ready, _scan_anchor), else_=_verdict_anchor),
    )
)
FIND_EDIT_PREDECESSOR = (
    sa.select(
        r.attempt_host.label("host"),
        sa.func.jsonb_extract_path_text(_control, "edit_seed", "spec", type_=r.string).label("spec"),
        sa.cast(
            sa.func.jsonb_extract_path_text(_control, "edit_seed", "max_heap_mb", type_=r.string), sa.Integer()
        ).label("max_heap_mb"),
        sa.func.jsonb_extract_path_text(_control, "edit_seed", "checkout", type_=r.string).label("checkout"),
        sa.func.jsonb_extract_path_text(_control, "edit_receipt", "file", type_=r.string).label("previous_source"),
        sa.func.jsonb_extract_path_text(_control, "edit_receipt", "record", type_=r.string).label("record"),
    )
    .select_from(_attempt_action)
    .where(
        _is_call,
        r.attempt_token == _token,
        _latest == _token,
        r.action_key == r.EDIT_CALL_ACTION,
        _edit_theory,
        sa.func.jsonb_extract_path_text(_control, "edit_receipt", "action", type_=r.string)
        == sa.bindparam("action", type_=r.string),
        sa.func.jsonb_extract_path_text(_control, "edit_receipt", "verdict", type_=r.string).in_(("passed", "failed")),
    )
)
STORE_SOURCE = (
    r.actions.update()
    .where(
        r.action_batch == sa.bindparam("source_batch", type_=r.uuid),
        r.action_key == sa.bindparam("action", type_=r.string),
    )
    .values(
        display_timings=sa.func.coalesce(_control, sa.func.jsonb_build_object()).op("||")(
            r.proof_source_display(sa.cast(_token, r.string), _source, sa.bindparam("toolchain_exact", type_=r.string))
        )
    )
)
CREATE_CARRIER = (
    r.actions.insert()
    .values(
        batch_id=_id,
        input_key=sa.bindparam("carrier", type_=r.string),
        ac_key=sa.bindparam("request_sha", type_=r.string),
        spec_sha256=sa.bindparam("request_sha", type_=r.string),
        theory=sa.bindparam("theory", type_=r.string),
        remaining_deps=1,
        state="waiting",
        tier=TIER,
        ready_at=sa.func.statement_timestamp(),
        display_timings=_control_write,
    )
    .returning(r.action_ready)
)
_build_key = sa.bindparam("build_key", type_=r.string)
_build_spec = sa.bindparam("spec_sha256", type_=r.string)
CREATE_EDIT_BUILD = r.actions.insert().values(
    batch_id=_id,
    input_key=_build_key,
    ac_key=sa.bindparam("build_ac_key", type_=r.string),
    spec_sha256=_build_spec,
    theory=sa.bindparam("theory", type_=r.string),
    remaining_deps=0,
    state="running",
    tier=TIER,
    last_claimed_at=sa.func.statement_timestamp(),
)
_registered = (r.action_batch == _id, r.action_key == _build_key)
END_EDIT_BUILD = (
    r.actions.update()
    .where(*_registered)
    .values(state=sa.bindparam("end_state", type_=r.string), finished_at=sa.func.statement_timestamp())
)
DROP_EDIT_BUILD = r.actions.delete().where(*_registered)
REGISTER_EDIT_LEASE = r.leases.update().where(r.lease_token == _token).values(input_key=_build_key)
PUT_REQUEST = r.batch_blobs.insert().values(
    batch_id=_id,
    sha256=sa.bindparam("request_sha", type_=r.string),
    content=sa.bindparam("request", type_=sa.LargeBinary()),
)
READ_REQUEST = sa.select(r.blob_content).where(
    r.blob_batch == _id,
    r.blob_sha256 == sa.bindparam("request_sha", type_=r.string),
)
DROP_REQUEST = r.batch_blobs.delete().where(r.blob_batch == _id)
SET_CONTROL = (
    r.actions.update()
    .where(r.action_batch == _id, r.action_key.in_(r.CALL_ACTIONS))
    .values(
        display_timings=_control_write,
    )
)
REQUEUE = SET_CONTROL.values(ready_at=sa.func.statement_timestamp()).returning(r.action_ready)
LAST_CLAIM = (
    r.actions.update()
    .where(r.action_batch == _id, r.action_key.in_(r.CALL_ACTIONS))
    .values(
        last_claimed_at=sa.func.clock_timestamp(),
    )
    .returning(r.action_last_claimed)
)
PROOF_CLAIM = LAST_CLAIM.values(
    attempts=r.action_attempts + 1,
    worker=sa.bindparam("worker", type_=r.string),
).returning(sa.func.pg_notify(sa.literal(GRANT_CHANNEL), sa.cast(_id, r.string)))
_held = (r.lease_batch == _id, r.lease_token == _token, r.lease_expiry > sa.func.statement_timestamp())
LEASE_CURRENT = sa.select(r.lease_token).where(*_held).with_for_update()
LEASE_END = r.leases.delete().where(*_held).returning(r.lease_token)
BATCH_END = (
    r.batches.update()
    .where(r.batch_id == _id)
    .values(
        state=sa.bindparam("state", type_=r.string),
        failure=sa.bindparam("failure", type_=r.string),
        ended_at=sa.func.statement_timestamp(),
    )
)
CARRIER_END = (
    r.actions.update()
    .where(r.action_batch == _id, r.action_key.in_(r.CALL_ACTIONS))
    .values(
        state=sa.bindparam("state", type_=r.string),
        finished_at=sa.func.statement_timestamp(),
    )
)
ATTEMPT_EXISTS = sa.select(r.attempt_token).where(r.attempt_batch == _id, r.attempt_token == _token)
_existing_cursor = sa.select(_position).where(_call_id == _id, _attempt == _token, _sequence == _seq).scalar_subquery()
FRAME_CURSOR = sa.select(sa.Nullable(_existing_cursor.label("cursor"))).where(ATTEMPT_EXISTS.exists())
APPEND_FRAME = _results.insert().values(
    call_id=_id,
    attempt_token=_token,
    seq=_seq,
    cursor=_cursor,
    content=sa.bindparam("content", type_=sa.LargeBinary()),
)
_page = (
    sa.select(_position, _attempt, _sequence, _frame)
    .where(_call_id == _id, _position > _cursor)
    .order_by(_position)
    .limit(PAGE_SIZE)
    .lateral()
)
PAGE = (
    sa.select(
        r.batch_state.label("state"), r.batch_mark.label("mark"), r.action_ready, _control.label("control"), *_page.c
    )
    .select_from(_call.outerjoin(_page, sa.true()))
    .where(r.batch_id == _id, _is_call)
    .order_by(_page.c.cursor)
)
BUILD_FRAME_CURSOR = sa.select(
    _existing_cursor.label("previous_cursor"),
    sa.select(sa.func.coalesce(sa.func.max(_position), 0)).where(_call_id == _id).scalar_subquery().label("cursor"),
)
BUILD_PAGE = (
    sa.select(_position, _attempt, _sequence, _frame, r.attempt_key.label("input_key"))
    .select_from(_results.join(r.attempts, r.attempt_token == _attempt))
    .where(_call_id == _id, _position > _cursor)
    .order_by(_position)
    .limit(PAGE_SIZE)
)
COLLECT_FRAMES = _results.delete().where(_call_id == _id)
MARK_COLLECTED = r.batches.update().where(r.batch_id == _id).values(check_mark=COLLECTED)
_pins = (
    sa.func.unnest(sa.bindparam("call_ids", type_=sa.ARRAY(r.uuid)))
    .table_valued(
        sa.column("id", r.uuid),
    )
    .render_derived()
)
PINS = (
    sa.select(_pins.c.id)
    .select_from(_pins)
    .where(
        ~sa.select(r.batch_id).where(r.batch_id == _pins.c.id, r.batch_mark == ACTIVE).exists(),
    )
)
NOTIFY = sa.select(sa.func.pg_notify(sa.literal(CHANNEL), sa.cast(_id, r.string)))
NOTIFY_READY = sa.select(
    sa.func.pg_notify(sa.literal(READY_CHANNEL), sa.bindparam("payload", value="", type_=r.string))
)
_listener_name = "holbuild-call-listener"
LISTENER_READY = sa.select(sa.func.set_config("application_name", _listener_name, False))
_activity = sa.table(
    "pg_stat_activity",
    sa.column("pid", r.integer),
    sa.column("datname", r.string),
    sa.column("application_name", r.string),
    schema="pg_catalog",
)
OTHER_LISTENER = sa.select(
    sa.select(_activity.c.pid)
    .where(
        _activity.c.datname == sa.func.current_database(),
        _activity.c.application_name == _listener_name,
        _activity.c.pid != sa.bindparam("listener_pid", type_=r.integer),
    )
    .exists()
)
METRICS = (
    sa.select(
        _outcome.label("outcome"),
        _off_host.label("off_host"),
        sa.func.count().label("count"),
    )
    .select_from(_call)
    .where(_is_call, r.action_key == ACTION, r.batch_state != "running", _outcome.is_not(None))
    .group_by(_outcome, _off_host)
)
RESULT_COUNT = sa.select(sa.func.count()).select_from(_results)

EDIT_METRICS = (
    sa.select(_EDIT_RESULT.label("receipt"), _control["publication"].label("publication"), _off_host.label("off_host"))
    .select_from(_call)
    .where(
        _is_call,
        r.action_key == r.EDIT_CALL_ACTION,
        sa.func.jsonb_extract_path_text(_control, "edit_receipt", "verdict", type_=r.string).is_not(None),
    )
)
