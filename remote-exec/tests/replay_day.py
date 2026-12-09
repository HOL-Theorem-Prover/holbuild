"""Read the recorded inputs for a coordinator replay."""

from bisect import bisect_left, bisect_right
from collections import defaultdict, deque
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path
from uuid import UUID

from pydantic import TypeAdapter

from remote_exec.coordinator.export import (
    ActionEventRow,
    ActionRow,
    AttemptRow,
    BatchRow,
    CheckSeedRow,
    EdgeRow,
    ExportRow,
    FleetSpanRow,
)
from remote_exec.formats import Batch, BatchAction

__all__ = ["AttemptPlan", "Day", "Placement", "Presence", "RunningHosts", "Sample", "Submission"]

SECOND = timedelta(seconds=1)


@dataclass(order=True, frozen=True)
class Sample:
    at: datetime
    available: int = field(compare=False)


@dataclass(frozen=True)
class Placement:
    host: str
    worker: str
    tiers: tuple[str, ...]
    rank: int


@dataclass
class Submission:
    row: BatchRow
    actions: dict[str, ActionRow] = field(default_factory=dict)
    edges: set[tuple[str, str]] = field(default_factory=set)
    retiered: set[str] = field(default_factory=set)

    def batch(self) -> Batch:
        return Batch(
            [BatchAction(a.input_key, a.ac_key, a.spec_sha256, a.theory) for a in self.actions.values()],
            sorted(self.edges),
        )

    def initial_tier(self, action: ActionRow) -> str:
        return "standard" if action.input_key in self.retiered else action.tier


@dataclass(frozen=True)
class Presence:
    worker: Placement
    state: str
    at: datetime
    until: datetime


class RunningHosts:
    def __init__(self, rows: list[AttemptRow], until: datetime) -> None:
        intervals: defaultdict[str, list[tuple[datetime, datetime]]] = defaultdict(list)
        for row in rows:
            if row.host is not None and row.outcome not in {"memory_refused", "declined", "give_back"}:
                intervals[row.host].append((row.leased_at, row.expired_at or row.ended_at or until))
        self.intervals: dict[str, list[tuple[datetime, datetime]]] = {}
        for host, leases in intervals.items():
            merged: list[tuple[datetime, datetime]] = []
            for start, end in sorted(leases):
                if merged and start <= merged[-1][1]:
                    first, last = merged.pop()
                    merged.append((first, max(last, end)))
                else:
                    merged.append((start, end))
            self.intervals[host] = merged
        self.until = until

    def contains(self, host: str, at: datetime) -> bool:
        intervals = self.intervals.get(host, [])
        i = bisect_right(intervals, (at, self.until))
        return bool(i and intervals[i - 1][0] <= at < intervals[i - 1][1])


class Day:
    def __init__(self, rows: list[ExportRow], since: datetime, until: datetime) -> None:
        self.rows = rows
        self.since = since
        self.until = until
        self.batches = {row.id: Submission(row) for row in rows if isinstance(row, BatchRow)}
        self.attempts = sorted(
            (row for row in rows if isinstance(row, AttemptRow) and row.type == "attempt"),
            key=lambda row: (row.leased_at, row.attempt_token),
        )
        self.seeds = [row for row in rows if isinstance(row, AttemptRow) and row.type == "saving_seed"]
        self.check_seeds = [row for row in rows if isinstance(row, CheckSeedRow)]
        self.spans = [row for row in rows if isinstance(row, FleetSpanRow) and row.worker and row.tiers]
        self.readings: dict[str, list[Sample]] = {}
        self.sizes: dict[str, int] = {}
        self.presence = self._presence()
        self.status_changes = {(span.worker.worker, span.at) for span in self.presence}
        self.evictions: dict[UUID, list[timedelta]] = {}
        self.recorded_evictions: list[tuple[str, datetime, datetime | None]] = []
        self.added_parents: dict[UUID, str] = {}
        self.cached_before_start: dict[str, datetime] = {}
        self._index_submissions()
        self._index_hosts()
        self._index_cache()

    @classmethod
    def load(cls, export: Path, since: datetime, until: datetime) -> "Day":
        parse = TypeAdapter(ExportRow)
        with export.open() as stream:
            return cls([parse.validate_json(line) for line in stream if line.strip()], since, until)

    def _index_submissions(self) -> None:
        missing_attempts: defaultdict[tuple[UUID, str], list[AttemptRow]] = defaultdict(list)
        for attempt in self.attempts:
            if attempt.outcome == "input-missing" and attempt.ended_at is not None:
                missing_attempts[attempt.batch_id, attempt.action_key].append(attempt)
        for row in self.rows:
            if isinstance(row, ActionRow):
                self.batches[row.batch_id].actions[row.input_key] = row
            elif isinstance(row, EdgeRow):
                self.batches[row.batch_id].edges.add((row.input_key, row.parent_key))
        for row in self.rows:
            if isinstance(row, ActionEventRow):
                batch = self.batches[row.batch_id]
                if row.kind == "tier_high":
                    batch.retiered.add(row.action_key)
                elif row.kind == "edge_added" and row.parent_key is not None:
                    batch.edges.discard((row.action_key, row.parent_key))
                    attempts = missing_attempts[row.batch_id, row.action_key]
                    index = bisect_right(attempts, row.at, key=lambda attempt: attempt.leased_at) - 1
                    if index >= 0 and (ended := attempts[index].ended_at) is not None and row.at <= ended:
                        self.added_parents[attempts[index].attempt_token] = row.parent_key

    def _index_hosts(self) -> None:
        sizes: defaultdict[str, list[int]] = defaultdict(list)
        names: defaultdict[str, set[str]] = defaultdict(set)
        readings: defaultdict[str, set[Sample]] = defaultdict(set)
        for span in self.spans:
            if span.worker is not None:
                names[span.host].add(span.worker)
        for row in self.attempts:
            if row.host is None:
                continue
            names[row.host].add(row.worker)
            if row.host_workers is not None:
                sizes[row.host].append(row.host_workers)
            if row.claim_read_at is not None and row.claim_mem_available is not None:
                readings[row.host].add(Sample(row.claim_read_at, row.claim_mem_available))
            if row.start_read_at is not None and row.start_mem_available is not None:
                readings[row.host].add(Sample(row.start_read_at, row.start_mem_available))
        for host, workers in names.items():
            observations = sizes[host]
            self.sizes[host] = max(observations, default=len(workers))
        self.readings = {host: sorted(samples) for host, samples in readings.items()}

    def _presence(self) -> list[Presence]:
        by_worker: defaultdict[str, list[Presence]] = defaultdict(list)
        for span in self.spans:
            if span.worker is not None and span.tiers:
                worker = Placement(span.host, span.worker, tuple(span.tiers), span.rank or 0)
                by_worker[worker.worker].append(
                    Presence(worker, span.state, span.started_at, span.ended_at or self.until)
                )
        starts: dict[str, list[datetime]] = {}
        for worker, spans in by_worker.items():
            spans.sort(key=lambda span: span.at)
            starts[worker] = [span.at for span in spans]
        observed: list[Presence] = []
        for attempt in self.attempts:
            if attempt.host is None or not attempt.tiers:
                continue
            end = attempt.ended_at or self.until
            i = bisect_right(starts.get(attempt.worker, []), attempt.leased_at)
            if i and by_worker[attempt.worker][i - 1].until >= end:
                continue
            worker = Placement(attempt.host, attempt.worker, tuple(attempt.tiers), attempt.rank or 0)
            observed.append(Presence(worker, "waiting", attempt.leased_at, end))
        # In a replay, a worker can finish its simulated lease earlier than it did on the recorded day.
        # An observed working interval supplies a worker, without reserving it for the original action.
        for spans in by_worker.values():
            spans.sort(key=lambda span: (span.at, span.state == "draining", span.until))
        return sorted(
            [span for spans in by_worker.values() for span in spans] + observed,
            key=lambda span: (span.at, span.state == "draining"),
        )

    def _index_cache(self) -> None:
        built: defaultdict[str, list[AttemptRow]] = defaultdict(list)
        for attempt in self.attempts:
            if attempt.ended_at is not None and attempt.outcome in ("built", "cached"):
                ac = self.batches[attempt.batch_id].actions[attempt.action_key].ac_key
                built[ac].append(attempt)
        for attempts in built.values():
            attempts.sort(key=lambda row: row.ended_at)
        for ac, attempts in built.items():
            index = bisect_right(attempts, self.since, key=lambda row: row.ended_at)
            if index and (ended := attempts[index - 1].ended_at) is not None:
                self.cached_before_start[ac] = ended
        for event in self.rows:
            if isinstance(event, ActionEventRow) and event.kind == "requeued":
                ac = self.batches[event.batch_id].actions[event.action_key].ac_key
                attempts = built[ac]
                index = bisect_left(attempts, event.at, key=lambda row: row.ended_at)
                previous = attempts[index - 1] if index else None
                ended = None if previous is None else previous.ended_at
                if previous is not None:
                    self.evictions.setdefault(previous.attempt_token, []).append(event.at - previous.ended_at)
                self.recorded_evictions.append((ac, event.at, ended))

    def memory(self, host: str, at: datetime) -> Sample | None:
        samples = self.readings.get(host, [])
        i = bisect_right(samples, Sample(at, 0))
        return samples[i - 1] if i and at - samples[i - 1].at <= 30 * SECOND else None


class AttemptPlan:
    def __init__(self, day: Day) -> None:
        self.per_action: defaultdict[tuple[UUID, str], deque[AttemptRow]] = defaultdict(deque)
        self.last: dict[tuple[UUID, str], AttemptRow] = {}
        self.same_input: dict[tuple[str, str], AttemptRow] = {}
        self.batches = day.batches
        for row in day.attempts:
            if not day.since < row.leased_at < day.until:
                continue
            key = row.batch_id, row.action_key
            self.per_action[key].append(row)
            self.last[key] = row
            self.same_input[row.action_key, row.spec_sha256] = row
        self.resumed = [
            (r.ended_at - r.leased_at, r.resume_kind)
            for r in day.attempts
            if r.ended_at
            and day.since <= r.leased_at < r.ended_at <= day.until
            and r.resume_kind in ("failed_prefix", "context", "deps")
        ]
        self.index = 0

    def next(self, batch: UUID, key: str) -> AttemptRow | None:
        attempts = self.per_action[batch, key]
        return attempts.popleft() if attempts else None

    def fallback(self, batch: UUID, key: str) -> AttemptRow | None:
        action = self.batches[batch].actions[key]
        return self.last.get((batch, key)) or self.same_input.get((key, action.spec_sha256))

    def resume(self) -> tuple[timedelta, str] | None:
        if not self.resumed:
            return None
        item = self.resumed[self.index % len(self.resumed)]
        self.index += 1
        return item
