"""Recompute room observations from a Step 2 export-attempts JSONL window.

The new-cap estimate uses ended_at as a lower bound for occupancy. The live
coordinator can keep charging an action after its result, until its root unlocks.
"""

import argparse
import heapq
import json
from collections import Counter, defaultdict
from collections.abc import Iterable
from dataclasses import dataclass, field
from datetime import datetime
from itertools import groupby
from pathlib import Path

from remote_exec.coordinator.export import AttemptRow

__all__ = ["RoomReport", "recompute_room"]


@dataclass
class RoomCounts:
    grants: int = 0
    recorded_refused: int = 0
    old_refused: int = 0
    mismatched_old_grants: int = 0
    ambiguous_old_grants: int = 0
    ambiguous_new_grants: Counter[int] = field(default_factory=Counter)
    refused_by_n: Counter[int] = field(default_factory=Counter)


@dataclass
class RoomReport:
    room_by_workers: dict[int, RoomCounts]
    concurrent_rechecks_by_workers: dict[int, Counter[int]]

    @property
    def matches_recording(self) -> bool:
        return not self.comparison_errors()

    def comparison_errors(self) -> list[str]:
        if not self.room_by_workers:
            return ["no ordinary grants with recorded room observations in the window"]
        counts = self.room_by_workers.values()
        errors: list[str] = []
        if mismatches := sum(group.mismatched_old_grants for group in counts):
            errors.append(f"{mismatches} clamped room refusals differ from their stored observations")
        if old_ties := sum(group.ambiguous_old_grants for group in counts):
            errors.append(f"{old_ties} tied grants can change a clamped room decision")
        if any(any(group.ambiguous_new_grants.values()) for group in counts):
            errors.append("tied grants can change a new room decision")
        return errors

    def json(self) -> dict:
        return {
            "room_by_workers": {
                size: {
                    "grants": count.grants,
                    "recorded_refused": count.recorded_refused,
                    "old_refused": count.old_refused,
                    "mismatched_old_grants": count.mismatched_old_grants,
                    "ambiguous_old_grants": count.ambiguous_old_grants,
                    "ambiguous_new_grants": dict(count.ambiguous_new_grants),
                    "refused_by_n": dict(count.refused_by_n),
                    "recorded_share": count.recorded_refused / count.grants,
                    "clamped_share": count.old_refused / count.grants,
                    "share_by_n": {n: refused / count.grants for n, refused in count.refused_by_n.items()},
                }
                for size, count in self.room_by_workers.items()
            },
            "concurrent_rechecks_by_workers": {
                size: dict(count) for size, count in self.concurrent_rechecks_by_workers.items()
            },
        }


@dataclass(frozen=True)
class RoomAtGrant:
    children: int
    workers: int
    in_flight: int

    @property
    def old_count(self) -> int:
        return self.children + min(self.in_flight, self.workers // 16)

    def new_count(self, n: int) -> int:
        checks = self.workers // 4 if self.workers != 7 else 0
        cap = self.workers + self.workers * n // 32
        return self.children + min(self.in_flight, checks, max(0, cap - self.children))


class _InFlight:
    def __init__(self, *, lease_deadline: bool = True) -> None:
        self.lease_deadline = lease_deadline
        self.ends: defaultdict[str, list[datetime]] = defaultdict(list)

    def end(self, row: AttemptRow) -> datetime:
        expired = row.expired_at if self.lease_deadline else None
        return expired or row.ended_at or datetime.max.replace(tzinfo=row.leased_at.tzinfo)

    def add(self, saver: str | None, row: AttemptRow) -> None:
        if saver is not None:
            heapq.heappush(self.ends[saver], self.end(row))

    def count(self, saver: str, now: datetime) -> int:
        ends = self.ends[saver]
        while ends and ends[0] <= now:
            heapq.heappop(ends)
        return len(ends)


def recompute_room(
    attempts: Iterable[AttemptRow],
    since: datetime,
    until: datetime,
) -> RoomReport:
    rows = sorted(
        (row for row in attempts if row.leased_at < until and (row.type == "attempt" or row.leased_at < since)),
        key=lambda row: (row.leased_at, row.attempt_token),
    )
    workers: dict[str, int] = {}
    counters: defaultdict[int, RoomCounts] = defaultdict(RoomCounts)
    concurrency: defaultdict[int, Counter[int]] = defaultdict(Counter)
    shadow = _InFlight()
    actual = _InFlight(lease_deadline=False)
    for at, simultaneous in groupby(rows, key=lambda row: row.leased_at):
        cohort = list(simultaneous)
        sizes: defaultdict[str, set[int]] = defaultdict(set)
        for row in cohort:
            if row.host is not None and row.host_workers is not None:
                sizes[row.host].add(row.host_workers)
        for host, observed in sizes.items():
            workers[host] = next(iter(observed)) if len(observed) == 1 else 0
        grants = [row for row in cohort if row.type == "attempt"]
        tied_old = Counter(
            row.target for row in grants if row.host is not None and row.target is not None and shadow.end(row) > at
        )
        tied_new = Counter(
            row.prior_saver
            for row in grants
            if row.target is not None and row.prior_saver is not None and actual.end(row) > at
        )
        for row in grants:
            if at >= since and row.host is not None and row.host_workers is not None and row.host_children is not None:
                if row.kind == "ordinary" and row.room_refused is not None:
                    old = RoomAtGrant(row.host_children, row.host_workers, shadow.count(row.host, at))
                    old_others = tied_old[row.host] - int(row.target == row.host and shadow.end(row) > at)
                    old_upper = RoomAtGrant(old.children, old.workers, old.in_flight + old_others)
                    refused = old.old_count >= old.workers
                    group = counters[old.workers]
                    group.grants += 1
                    group.recorded_refused += row.room_refused
                    group.old_refused += refused
                    group.mismatched_old_grants += refused != row.room_refused
                    group.ambiguous_old_grants += not refused and old_upper.old_count >= old.workers
                    new = RoomAtGrant(old.children, old.workers, actual.count(row.host, at))
                    new_others = tied_new[row.host] - int(
                        row.target is not None and row.prior_saver == row.host and actual.end(row) > at
                    )
                    new_upper = RoomAtGrant(new.children, new.workers, new.in_flight + new_others)
                    for n in (2, 3, 4):
                        refused = new.new_count(n) >= new.workers
                        group.refused_by_n[n] += refused
                        if not refused and new_upper.new_count(n) >= new.workers:
                            group.ambiguous_new_grants[n] += 1
            if at >= since and row.target is not None and row.prior_saver is not None:
                saver = row.prior_saver
                others = tied_new[saver] - int(actual.end(row) > at)
                concurrency[workers.get(saver, 0)][1 + actual.count(saver, at) + others] += 1
        for row in grants:
            if row.target is not None:
                actual.add(row.prior_saver, row)
            # Step 2 used target as the saver and did not add grants without a host.
            if row.host is not None:
                shadow.add(row.target, row)
    return RoomReport(dict(counters), dict(concurrency))


def _attempts(path: Path) -> Iterable[AttemptRow]:
    with path.open() as file:
        for line in file:
            item = json.loads(line)
            if item["type"] in ("attempt", "saving_seed"):
                yield AttemptRow.model_validate(item)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("--since", required=True, type=datetime.fromisoformat)
    parser.add_argument("--until", required=True, type=datetime.fromisoformat)
    args = parser.parse_args()
    if args.since.tzinfo is None or args.until.tzinfo is None or args.since >= args.until:
        parser.error("--since and --until must be increasing ISO 8601 instants with time zones")
    report = recompute_room(_attempts(args.export), args.since, args.until)
    print(json.dumps(report.json(), indent=2, sort_keys=True))
    if errors := report.comparison_errors():
        raise SystemExit("\n".join(errors))


if __name__ == "__main__":
    main()
