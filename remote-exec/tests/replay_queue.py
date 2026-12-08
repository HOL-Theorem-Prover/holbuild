"""Reconstruct the exported queue at a certified point in time."""

from dataclasses import dataclass, field
from datetime import datetime
from uuid import UUID

from remote_exec.coordinator.export import (
    ActionEventRow,
    ActionRow,
    AttemptRow,
    BatchRow,
    CoordinatorCoverage,
    EdgeRow,
    ExportRow,
    ObservationGapRow,
    ProcessEpochRow,
)

__all__ = ["Queue", "QueueAction", "rebuild"]


@dataclass
class QueueAction:
    state: str
    tier: str
    attempts: int = 0
    interruptions: int = 0
    parents: int = 0
    ready_at: datetime | None = field(default=None, compare=False)


@dataclass
class Queue:
    actions: dict[tuple[UUID, str], QueueAction]
    leases: set[UUID]
    outlined: set[UUID]
    edges: set[tuple[UUID, str, str]]


def rebuild(rows: list[ExportRow], at: datetime) -> Queue:
    cohort = [row for row in rows if isinstance(row, BatchRow) and row.created_at <= at]
    assert all(row.recorded_from_submission for row in cohort)
    batches = {row.id for row in cohort}
    events = [row for row in rows if isinstance(row, ActionEventRow)]
    retiered = {(row.batch_id, row.action_key) for row in events if row.kind == "tier_high"}
    actions = {
        (row.batch_id, row.input_key): QueueAction(
            "waiting", "standard" if (row.batch_id, row.input_key) in retiered else row.tier
        )
        for row in rows
        if isinstance(row, ActionRow) and row.batch_id in batches
    }
    added = {(row.batch_id, row.action_key, row.parent_key) for row in events if row.kind == "edge_added"}
    edges = {
        (row.batch_id, row.input_key, row.parent_key)
        for row in rows
        if isinstance(row, EdgeRow)
        and row.batch_id in batches
        and (row.batch_id, row.input_key, row.parent_key) not in added
    }
    leased = [row for row in rows if isinstance(row, AttemptRow) and row.type == "attempt" and row.leased_at <= at]
    changes = [(row.at, 0, row.id, row) for row in events if row.at <= at]
    changes += [(row.leased_at, 1, row.attempt_token.int, row) for row in leased]
    changes += [
        (row.ended_at, 2, row.attempt_token.int, row)
        for row in leased
        if row.ended_at is not None and row.ended_at <= at
    ]
    for event_at, phase, _, row in sorted(changes):
        action = actions[row.batch_id, row.action_key]
        if isinstance(row, ActionEventRow):
            if row.kind == "edge_added":
                assert row.parent_key is not None
                edges.add((row.batch_id, row.action_key, row.parent_key))
            elif row.kind == "tier_high":
                action.tier = "high"
            else:
                action.state = row.left_state
                if row.kind == "ready" and action.ready_at is None:
                    action.ready_at = event_at
                elif row.kind in ("requeued", "parent_requeued"):
                    action.ready_at = None
        elif phase == 1:
            action.attempts += 1
            action.state = "running"
            action.ready_at = row.ready_at
        else:
            assert row.left_state is not None
            action.state = row.left_state
            action.attempts -= row.counted != "attempt"
            action.interruptions += row.counted == "interruption"
            if action.state == "waiting" and row.outcome not in ("give_back", "memory_refused"):
                action.ready_at = None
    ahead_actions = {
        (row.batch_id, row.action_key)
        for row in leased
        if row.leased_ahead and (row.ended_at is None or row.ended_at > at)
    }
    for batch, child, parent in edges:
        if actions[batch, child].state in ("ready", "waiting") or (batch, child) in ahead_actions:
            actions[batch, child].parents += actions[batch, parent].state != "done"
    open_leases = {
        row.attempt_token
        for row in leased
        if (row.ended_at is None or row.ended_at > at) and (row.expired_at is None or row.expired_at > at)
    }
    certified = [row for row in rows if isinstance(row, ProcessEpochRow) and row.started_at <= at <= row.last_alive_at]
    coverage = next(row for row in rows if isinstance(row, CoordinatorCoverage))
    assert not coverage.incomplete and len(certified) == 1, "uncertified replay time"
    epoch = certified[0]
    startup = epoch.started_at
    assert not any(
        isinstance(row, ObservationGapRow)
        and row.reason != "publish"
        and row.process_id == epoch.process_id
        and row.at <= at
        and row.attempt_token in open_leases
        for row in rows
    ), "uncertain outline"
    outlines = {
        row.attempt_token
        for row in leased
        if row.attempt_token in open_leases and row.outlined_at is not None and startup <= row.outlined_at <= at
    }
    outlines.update(
        row.attempt_token
        for row in events
        if row.kind == "outlined" and startup <= row.at <= at and row.attempt_token in open_leases
    )
    return Queue(actions, open_leases, outlines, edges)
