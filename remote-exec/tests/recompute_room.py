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
    ambiguous_old_grants: int = 0
    refused_by_n: Counter[int] = field(default_factory=Counter)


@dataclass
class RoomReport:
    room_by_workers: dict[int, RoomCounts]
    concurrent_rechecks_by_workers: dict[int, Counter[int]]

    @property
    def matches_recording(self) -> bool:
        return bool(self.room_by_workers) and all(
            group.ambiguous_old_grants == 0 and group.old_refused == group.recorded_refused
            for group in self.room_by_workers.values()
        )

    def json(self) -> dict:
        return {
            "room_by_workers": {
                size: {
                    "grants": count.grants,
                    "recorded_refused": count.recorded_refused,
                    "old_refused": count.old_refused,
                    "ambiguous_old_grants": count.ambiguous_old_grants,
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
        (row for row in attempts if row.type == "attempt" and row.leased_at < until),
        key=lambda row: (row.leased_at, row.attempt_token),
    )
    sizes: defaultdict[str, Counter[int]] = defaultdict(Counter)
    for row in rows:
        if row.host is not None and row.host_workers is not None:
            sizes[row.host][row.host_workers] += 1
    workers = {host: sizes_at_grants.most_common(1)[0][0] for host, sizes_at_grants in sizes.items()}
    counters: defaultdict[int, RoomCounts] = defaultdict(RoomCounts)
    concurrency: defaultdict[int, Counter[int]] = defaultdict(Counter)
    shadow = _InFlight()
    actual = _InFlight(lease_deadline=False)
    for at, simultaneous in groupby(rows, key=lambda row: row.leased_at):
        grants = list(simultaneous)
        tied = Counter(
            row.target for row in grants if row.host is not None and row.target is not None and shadow.end(row) > at
        )
        for row in grants:
            if at < since:
                continue
            if row.host is not None and row.host_workers is not None and row.host_children is not None:
                if row.kind == "ordinary" and row.room_refused is not None:
                    room = RoomAtGrant(row.host_children, row.host_workers, shadow.count(row.host, at))
                    group = counters[room.workers]
                    group.grants += 1
                    group.recorded_refused += row.room_refused
                    group.old_refused += room.old_count >= room.workers
                    others = tied[row.host] - int(row.target == row.host and shadow.end(row) > at)
                    if room.old_count < room.workers and others:
                        upper = RoomAtGrant(room.children, room.workers, room.in_flight + others)
                        group.ambiguous_old_grants += upper.old_count >= room.workers
                    for n in (2, 3, 4):
                        group.refused_by_n[n] += room.new_count(n) >= room.workers
            if row.target is not None and row.prior_saver is not None:
                saver = row.prior_saver
                concurrency[workers.get(saver, 0)][1 + actual.count(saver, at)] += 1
            if row.target is not None:
                actual.add(row.prior_saver, row)
        # Step 2 used target as the saver and did not add grants without a host.
        for row in grants:
            if row.host is not None:
                shadow.add(row.target, row)
    return RoomReport(dict(counters), dict(concurrency))


def _attempts(path: Path) -> Iterable[AttemptRow]:
    with path.open() as file:
        for line in file:
            item = json.loads(line)
            if item["type"] == "attempt":
                yield AttemptRow.model_validate(item)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("--since", required=True, type=datetime.fromisoformat)
    parser.add_argument("--until", required=True, type=datetime.fromisoformat)
    args = parser.parse_args()
    report = recompute_room(_attempts(args.export), args.since, args.until)
    print(json.dumps(report.json(), indent=2, sort_keys=True))
    if not report.matches_recording:
        raise SystemExit("recomputed clamped room refusals differ from the stored observations")


if __name__ == "__main__":
    main()
