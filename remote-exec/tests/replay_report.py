"""Metrics shared by the recorded day and the simulated day."""

from bisect import bisect_left
from collections import Counter, defaultdict, deque
from dataclasses import asdict, dataclass, field
from datetime import datetime, timedelta
from uuid import UUID

from replay_day import Day, RunningHosts

from remote_exec.coordinator.export import CHECK_WINDOW, ActionEventRow, AttemptRow
from remote_exec.coordinator.summary import RESULTLESS, CheckRow, Wait
from remote_exec.memory_shadow import MEMORY_WINDOW, MemoryReading, memory_gate

__all__ = ["recorded_memory", "report", "windows"]


@dataclass
class Window:
    rechecks: int = 0
    no_saved_state: int = 0
    satisfied_by_peer: int = 0
    kept_saver_misses: int = 0
    misses: Counter[str] = field(default_factory=Counter)
    dispatch: Counter[str] = field(default_factory=Counter)
    held_by: Counter[str] = field(default_factory=Counter)
    warm_saver: Counter[str] = field(default_factory=Counter)
    check_worker_resumes: Counter[str] = field(default_factory=Counter)
    first_waits: list[float] = field(default_factory=list)
    recheck_waits: list[float] = field(default_factory=list)
    batch_waits: list[float] = field(default_factory=list)
    end_to_end: list[float] = field(default_factory=list)

    def json(self) -> dict:
        return {
            "rechecks": self.rechecks,
            "no_saved_state": self.no_saved_state,
            "satisfied_by_peer": self.satisfied_by_peer,
            "miss_rate": sum(self.misses.values()) / self.rechecks if self.rechecks else None,
            "misses": dict(self.misses),
            "dispatch": dict(self.dispatch),
            "held_by": dict(self.held_by),
            "kept_saver_miss_share": self.kept_saver_misses / sum(self.misses.values()) if self.misses else 0,
            "warm_saver": dict(self.warm_saver),
            "check_worker_resumes": dict(self.check_worker_resumes),
            "first_check_wait": asdict(Wait.of(self.first_waits)),
            "recheck_wait": asdict(Wait.of(self.recheck_waits)),
            "batch_build_wait": asdict(Wait.of(self.batch_waits)),
            "end_to_end": asdict(Wait.of(self.end_to_end)),
        }


def windows(since: datetime, until: datetime):
    evening = since.replace(hour=15, minute=0, second=0, microsecond=0)
    if evening + timedelta(hours=4) <= since:
        evening += timedelta(days=1)
    return {
        "whole_day": (since, until),
        "15_to_19_utc": (evening, evening + timedelta(hours=4)),
        "17_utc": (evening + timedelta(hours=2), evening + timedelta(hours=3)),
    }


def report(
    day: Day,
    rows: list[AttemptRow],
    events: list[ActionEventRow] | None = None,
    *,
    batch_ends: dict[UUID, datetime | None] | None = None,
) -> dict[str, dict]:
    recorded_events = [row for row in day.rows if isinstance(row, ActionEventRow)]
    if events is None:
        events = recorded_events
    if batch_ends is None:
        batch_ends = {key: batch.row.ended_at for key, batch in day.batches.items()}
    working = RunningHosts(rows, day.until)
    peers = [
        row for row in events if row.kind == "finished_by_peer" and day.batches[row.batch_id].row.check_mark is not None
    ]
    history = [
        row for row in day.attempts if (ended := row.expired_at or row.ended_at) is not None and ended <= day.since
    ]
    observations = {row.attempt_token: row for row in (*history, *rows)}
    saves = defaultdict(list)
    history_checks: defaultdict[str, set[tuple[datetime, UUID]]] = defaultdict(set)
    publications: defaultdict[tuple[str, str], list[tuple[datetime, datetime]]] = defaultdict(list)
    for row in (*day.seeds, *observations.values()):
        at = row.ended_at
        if at is not None and row.saved and row.host and row.locality_key:
            saves[row.locality_key].append((at, row.host))
            if row.published_at is not None:
                publications[row.locality_key, row.host].append((at, row.published_at))
    for seed in day.check_seeds:
        history_checks[seed.locality_key].add((seed.at, seed.batch_id))
    for row in observations.values():
        if row.locality_key and day.batches[row.batch_id].row.check_mark is not None:
            history_checks[row.locality_key].add((row.leased_at, row.batch_id))
    earlier_peers = [
        row
        for row in recorded_events
        if row.at < day.since
        and row.kind == "finished_by_peer"
        and day.batches[row.batch_id].row.check_mark is not None
    ]
    for row in (*earlier_peers, *peers):
        batch = day.batches[row.batch_id]
        key = " ".join(filter(None, (batch.actions[row.action_key].theory, batch.row.checkout)))
        history_checks[key].add((row.at, row.batch_id))
    for items in saves.values():
        items.sort()
    checks = {key: sorted(items) for key, items in history_checks.items()}
    attempts = defaultdict(list)
    for row in rows:
        attempts[row.batch_id].append(row)
    result = {}
    for name, (start, end) in windows(day.since, day.until).items():
        metrics = Window(
            satisfied_by_peer=sum(
                start <= day.batches[peer.batch_id].row.created_at < end
                and peer.at <= end
                and not any(row.leased_at <= end for row in attempts.get(peer.batch_id, ()))
                for peer in peers
            ),
            end_to_end=[
                (ended - submitted.created_at).total_seconds()
                for key, ended in batch_ends.items()
                if ended is not None
                and ended <= end
                and (submitted := day.batches[key].row).check_mark is not None
                and start <= submitted.created_at < end
            ],
        )
        for batch, batch_attempts in attempts.items():
            submitted = day.batches[batch].row
            if submitted.check_mark is None:
                for row in batch_attempts:
                    if row.action_class == "build" and start <= row.leased_at < end and row.ready_at is not None:
                        metrics.batch_waits.append((row.leased_at - row.ready_at).total_seconds())
                continue
            if not start <= submitted.created_at < end:
                continue
            visible = [row for row in batch_attempts if row.leased_at <= end]
            metrics.check_worker_resumes.update(
                row.resume_kind or "none"
                for row in visible
                if row.kind == "check"
                and row.ended_at is not None
                and row.ended_at <= end
                and row.outcome is not None
                and row.outcome not in RESULTLESS
            )
            if not visible:
                continue
            judged = max(
                visible,
                key=lambda row: (
                    row.outcome is not None
                    and row.outcome not in RESULTLESS
                    and row.ended_at is not None
                    and row.ended_at <= end,
                    row.leased_at,
                    row.attempt_token,
                ),
            )
            observe(
                metrics,
                day,
                working,
                judged,
                visible,
                saves[judged.locality_key],
                checks.get(judged.locality_key, ()),
                publications.get((judged.locality_key, judged.host), ()),
                end,
            )
        result[name] = metrics.json()
    return result


def observe(
    metrics: Window,
    day: Day,
    working: RunningHosts,
    row: AttemptRow,
    attempts,
    saves,
    checks,
    publications,
    until: datetime,
) -> None:
    save_index = bisect_left(saves, (row.leased_at, ""))
    saver = saves[save_index - 1][1] if save_index else None
    start = bisect_left(checks, (row.leased_at - CHECK_WINDOW, UUID(int=0)))
    covered = False
    for at, batch in checks[start:]:
        if at >= row.leased_at:
            break
        if batch != row.batch_id:
            covered = True
            break
    if row.dispatch is not None:
        metrics.dispatch[row.dispatch] += 1
    if row.ready_at is not None:
        waits = metrics.recheck_waits if row.prior_saver is not None else metrics.first_waits
        waits.append((row.leased_at - row.ready_at).total_seconds())
    if not covered or not any(at is not None and at <= until for at in (row.ended_at, row.expired_at)):
        return
    if saver is None:
        metrics.no_saved_state += 1
        return
    metrics.rechecks += 1
    judged = CheckRow(
        attempt_token=row.attempt_token,
        host=row.host,
        prior_saver=row.prior_saver,
        target=row.target,
        dispatch=row.dispatch,
        ready_at=row.ready_at,
        leased_at=row.leased_at,
        covered=True,
        finished=True,
        ran=row.outcome is not None
        and row.outcome not in RESULTLESS
        and row.ended_at is not None
        and row.ended_at <= until,
        saver=saver,
        has_save=True,
        refused_before=any(a.leased_at < row.leased_at and a.outcome == "memory_refused" for a in attempts),
        refused=row.outcome == "memory_refused" and row.ended_at is not None and row.ended_at <= until,
    )
    warm = day.sizes.get(saver) == 7
    if judged.hit:
        metrics.warm_saver["hit"] += int(warm)
        return
    metrics.warm_saver["miss"] += int(warm)
    metrics.misses[judged.miss] += 1
    if judged.miss == "held" and row.ready_at is not None:
        hold_at = row.ready_at + timedelta(seconds=0.5)
        pending = any(start <= hold_at < end for start, end in publications)
        metrics.held_by["pending_upload" if pending else "worker"] += 1
    metrics.kept_saver_misses += working.contains(saver, row.leased_at)


def recorded_memory(day: Day) -> dict[int, dict[str, int]]:
    """Apply the shared memory test to each recorded re-check at its saver's own latest reading."""
    starts: defaultdict[str, deque[datetime]] = defaultdict(deque)
    by_size: defaultdict[int, Counter[str]] = defaultdict(Counter)
    for row in day.attempts:
        saver, at = row.prior_saver, row.leased_at
        if saver is None or day.batches[row.batch_id].row.check_mark is None or at >= day.until:
            continue
        recent = starts[saver]
        while recent and recent[0] <= at - MEMORY_WINDOW:
            recent.popleft()
        sample = day.memory(saver, at)
        reading = None if sample is None else MemoryReading(sample.at, sample.available)
        decision = memory_gate(at, reading, len(recent))
        if decision == "pass":
            recent.append(at)
        if at >= day.since:
            by_size[day.sizes.get(saver, 0)][decision] += 1
    return {size: dict(outcomes) for size, outcomes in sorted(by_size.items())}
