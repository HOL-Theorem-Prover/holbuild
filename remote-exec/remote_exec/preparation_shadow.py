"""Replay worker preparation records without admitting work.

Input is the worker log, including lines from SML drivers. Times and offsets
are microseconds since the Unix epoch and source bytes, respectively.
"""

import argparse
import sys
from collections import defaultdict
from collections.abc import Iterable
from dataclasses import dataclass, field
from datetime import datetime
from hashlib import blake2b
from heapq import heapify, heappop, heappush
from pathlib import Path
from typing import Annotated, Literal

from pydantic import BaseModel, Field, TypeAdapter

from remote_exec.call_work import ClaimTrace

__all__ = ["replay"]

_PREFIX = "holbuild-preparation-v1 "
_TARGET_US = 100_000
# A successful pre-claim sample covers a claim (up to 50 s) and its retry gap.
_MEMORY_SAMPLE_US = 60_000_000


class _WorkerEvent(BaseModel):
    host: str
    worker: str
    kind: Literal["ordinary", "check"]


class _Span(_WorkerEvent):
    event: Literal["idle", "claim", "memory-wait"]
    start_us: int
    end_us: int
    attempt: str | None = None
    claim: ClaimTrace | None = None


class _Exit(_WorkerEvent):
    event: Literal["drain", "idle-exit", "exit"]
    at_us: int


class _Room(_WorkerEvent):
    event: Literal["memory-room"]
    at_us: int
    charge_bytes: int
    spare_bytes: int


class _Reservation(BaseModel):
    at_us: int
    attempt: str
    reservation: str


class _Request(_Reservation):
    event: Literal["reservation-request"]
    charge_bytes: int


class _Transition(_Reservation):
    event: Literal["reservation-wait", "reservation-release", "reservation-cancelled"]


class _Grant(_Reservation):
    event: Literal["reservation-grant"]
    spare_bytes: int


class _Declaration(BaseModel):
    start: int
    end: int
    elapsed_us: int
    finished: bool
    kept: bool


class _Declarations(BaseModel):
    event: Literal["declarations"]
    attempt: str
    generation: str
    offset: int
    rows: list[_Declaration]


class _Checked(BaseModel):
    event: Literal["checked"]
    attempt: str
    generation: str
    at_us: int
    declarations: int
    prefix_complete: bool


type _LogRecord = _Span | _Exit | _Room | _Request | _Grant | _Transition | _Declarations | _Checked
_Record = TypeAdapter(Annotated[_LogRecord, Field(discriminator="event")])


class _Target(BaseModel):
    resume_at: int
    save_at: int
    replay_at_us: int


def _targets(rows: Iterable[_Declaration]) -> list[_Target]:
    targets: list[_Target] = []
    resume = elapsed = replayed = 0
    for row in rows:
        if not row.finished:
            break
        if row.kept:
            resume = row.end
            elapsed = 0
            continue
        elapsed += row.elapsed_us
        if elapsed > _TARGET_US:
            replayed += elapsed
            targets.append(_Target(resume_at=resume, save_at=row.end, replay_at_us=replayed))
            # The new checkpoint splits the gap. Continue this replay until
            # the next previously saved state or the last selected boundary.
            resume, elapsed = row.end, 0
    return targets


class _Preparation(BaseModel):
    host: str
    worker: str | None = None
    request: str
    attempt: str
    file: str
    eligible_us: int
    started_us: int | None = None
    stopped_us: int | None = None
    reason: str
    targets: list[_Target]
    saves: list[int] = Field(default_factory=list)


class _Foreground(BaseModel):
    host: str
    attempt: str
    kind: Literal["claim", "reservation"]
    requested_us: int
    granted_us: int | None
    added_us: int = 0
    ready_us: int | None = None
    returned_us: int | None = None
    reservation: str | None = None


class _Report(BaseModel):
    since_us: int
    until_us: int
    save_us: int
    reclaim_us: int
    hosts: list[str]
    preparations: list[_Preparation]
    foreground: list[_Foreground]
    claims_missing_timing: int
    orphan_reservations: int
    incomplete_reservations: int


@dataclass(slots=True)
class _Running:
    preparation: _Preparation
    ends_us: int
    charge_bytes: int
    saves: list[_Target]


@dataclass(slots=True)
class _Host:
    idle: dict[str, int] = field(default_factory=dict)
    waiting: set[str] = field(default_factory=set)
    preclaim_release: dict[str, int] = field(default_factory=dict)
    pending: list[_Preparation] = field(default_factory=list)
    running: _Running | None = None
    releasing: _Running | None = None
    release_us: int = 0
    spare_bytes: int = 0
    charge_bytes: int = 0
    room_us: int | None = None


@dataclass(frozen=True)
class _Ready:
    trace: ClaimTrace
    at_us: int


@dataclass(frozen=True)
class _Mark:
    span: _Span
    start: bool


@dataclass(frozen=True)
class _Wake:
    host: str


type _Event = _Mark | _Room | _Exit | _Ready | _Preparation | _Request | _Grant | _Transition | _Wake


class _Trace:
    def __init__(self, lines: Iterable[str]) -> None:
        self.claims: dict[str, _Span] = {}
        self.reservations: dict[str, _Request] = {}
        self.grants: dict[str, _Grant] = {}
        self.hosts: set[str] = set()
        self.checked: dict[str, _Checked] = {}
        self.chunks: dict[tuple[str, str], dict[int, list[_Declaration]]] = defaultdict(dict)
        self.events: list[tuple[int, int, int, _Event]] = []
        self.terminal: set[str] = set()
        requests: dict[str, _Ready] = {}
        seen: set[bytes] = set()
        for line in lines:
            _, prefix, payload = line.partition(_PREFIX)
            if not prefix:
                continue
            fingerprint = blake2b(payload.strip().encode(), digest_size=16).digest()
            if fingerprint not in seen:
                seen.add(fingerprint)
                self._add(_Record.validate_json(payload))
        for span in self.claims.values():
            claim = span.claim
            if claim is not None and claim.file is not None and claim.ready_us is not None:
                current = requests.get(claim.request)
                if current is None or claim.ready_us < current.at_us:
                    requests[claim.request] = _Ready(claim, claim.ready_us)
        for request in requests.values():
            self.push(request.at_us, request)

    def push(self, at_us: int, event: _Event) -> None:
        # Resolve exact clock ties in request-before-grant order even when
        # log chunks were fetched out of order.
        priority = 1 if isinstance(event, _Request) else 2
        self.events.append((at_us, priority, len(self.events), event))

    def _add(self, record: _LogRecord) -> None:
        if isinstance(record, _WorkerEvent):
            self.hosts.add(record.host)
        match record:
            case _Span():
                self._span(record)
            case _Exit() | _Room():
                self.push(record.at_us, record)
            case _Request():
                self.reservations[record.reservation] = record
                self.push(record.at_us, record)
            case _Grant():
                self.grants[record.reservation] = record
                self.push(record.at_us, record)
            case _Transition():
                if record.event in ("reservation-release", "reservation-cancelled"):
                    self.terminal.add(record.reservation)
                self.push(record.at_us, record)
            case _Declarations():
                self.chunks[record.attempt, record.generation][record.offset] = record.rows
            case _Checked():
                previous = self.checked.get(record.attempt)
                if previous is None or previous.at_us < record.at_us:
                    self.checked[record.attempt] = record

    def _span(self, record: _Span) -> None:
        match record:
            case _Span(event="claim", attempt=str(attempt)):
                self.claims[attempt] = record
            case _Span(event="idle", kind="check"):
                return
            case _Span(event="idle" | "memory-wait"):
                self.push(record.start_us, _Mark(record, True))
            case _Span():
                pass
        self.push(record.end_us, _Mark(record, False))


class _Replay:
    def __init__(self, trace: _Trace, until_us: int, save_us: int, reclaim_us: int) -> None:
        self.trace = trace
        self.until_us = until_us
        self.save_us = save_us
        self.reclaim_us = reclaim_us
        self.hosts: dict[str, _Host] = defaultdict(_Host)
        self.latest: dict[str, _Ready] = {}
        self.foreground: list[_Foreground] = []
        self.memory: dict[str, _Foreground] = {}
        self.preparations: list[_Preparation] = []
        self._order = 0

    def _start(self, at: int, name: str, host: _Host) -> None:
        if not host.pending or not host.idle or host.running or host.waiting or at < host.release_us:
            return
        if (
            host.room_us is None
            or at - host.room_us > _MEMORY_SAMPLE_US
            or not host.charge_bytes
            or host.spare_bytes < 2 * host.charge_bytes
        ):
            return
        prep = host.pending.pop(0)
        prep.started_us = at
        prep.worker = min(host.idle)
        saves: list[_Target] = []
        for target in prep.targets:
            saves.append(target)
            if len(saves) * self.save_us > 3 * target.replay_at_us:
                break
        end = at + saves[-1].replay_at_us + len(saves) * self.save_us
        host.running = _Running(prep, end, host.charge_bytes, saves)
        self._wake(name, end)

    def _wake(self, host: str, at: int) -> None:
        self._order += 1
        heappush(self.trace.events, (at, 0, self._order, _Wake(host)))

    def _stop(self, host: _Host, at: int, reason: str) -> None:
        running = host.running
        if running is None:
            return
        prep = running.preparation
        prep.stopped_us, prep.reason = at, reason
        assert prep.started_us is not None
        prep.saves = [
            target.save_at
            for index, target in enumerate(running.saves, 1)
            if prep.started_us + target.replay_at_us + index * self.save_us <= at
        ]
        host.running = None
        if reason not in ("finished", "window-end"):
            host.releasing = running
            host.release_us = at + self.reclaim_us
            self._wake(prep.host, host.release_us)

    def _reservation(self, at: int, event: _Request | _Grant | _Transition) -> str | None:
        claim = self.trace.claims.get(event.attempt)
        request = self.trace.reservations.get(event.reservation)
        if claim is None or request is None:
            return None
        host = self.hosts[claim.host]
        match event.event:
            case "reservation-request":
                grant = self.trace.grants.get(event.reservation)
                granted = None if grant is None else grant.at_us
                result = _Foreground(
                    host=claim.host,
                    attempt=event.attempt,
                    kind="reservation",
                    requested_us=at,
                    granted_us=granted,
                    reservation=event.reservation,
                )
                self.foreground.append(result)
                self.memory[event.reservation] = result
            case "reservation-wait":
                host.waiting.add(event.reservation)
                host.room_us = None
                self._stop(host, at, "reservation-wait")
            case "reservation-grant":
                host.waiting.discard(event.reservation)
                if claim.kind == "ordinary":
                    self._ordinary_grant(host, event, request.charge_bytes)
            case "reservation-release":
                # A child can still hold the lock after its parent closes the lease descriptor.
                pass
            case "reservation-cancelled":
                host.waiting.discard(event.reservation)
        return claim.host

    def _ordinary_grant(self, host: _Host, event: _Grant, charge_bytes: int) -> None:
        at = event.at_us
        host.room_us = None if host.waiting else at
        host.spare_bytes = event.spare_bytes - charge_bytes
        lease = host.running or (host.releasing if at < host.release_us else None)
        if lease is not None and host.spare_bytes < lease.charge_bytes:
            host.room_us = None
            self._stop(host, at, "reservation")
            self.memory[event.reservation].added_us = max(0, host.release_us - at)

    def _mark(self, at: int, mark: _Mark) -> str:
        span = mark.span
        host = self.hosts[span.host]
        match span.event:
            case "idle":
                if mark.start:
                    host.idle[span.worker] = span.end_us
                elif host.idle.get(span.worker) == at:
                    del host.idle[span.worker]
            case "memory-wait":
                if mark.start:
                    host.waiting.add(span.worker)
                    host.room_us = None
                    self._stop(host, at, "pre-claim-memory-wait")
                    if span.kind == "ordinary":
                        host.preclaim_release[span.worker] = host.release_us
                else:
                    host.waiting.discard(span.worker)
            case "claim":
                delay = max(0, host.preclaim_release.pop(span.worker, 0) - span.start_us)
                if span.attempt is not None:
                    self._claim(at, span, host, span.attempt, delay)
        return span.host

    def _claim(self, at: int, span: _Span, host: _Host, attempt: str, delay: int) -> None:
        host.idle.pop(span.worker, None)
        if host.running is not None and host.running.preparation.worker == span.worker:
            self._stop(host, at, "claim")
        releasing = host.releasing
        if releasing and releasing.preparation.worker == span.worker:
            delay = max(delay, host.release_us - at)
        self.foreground.append(
            _Foreground(
                host=span.host,
                attempt=attempt,
                kind="claim",
                requested_us=span.start_us,
                granted_us=span.claim.leased_us if span.claim is not None else None,
                added_us=delay,
                ready_us=span.claim.ready_us if span.claim is not None else None,
                returned_us=at,
            )
        )

    def _ready(self, event: _Ready) -> None:
        file = event.trace.file
        assert file is not None
        self.latest[file] = event
        for host in self.hosts.values():
            if host.running and host.running.preparation.file == file:
                self._stop(host, event.at_us, "new-request")
            for prep in host.pending:
                if prep.file == file:
                    prep.reason = "superseded"
            host.pending = [prep for prep in host.pending if prep.file != file]

    def _offer(self, event: _Preparation) -> None:
        latest = self.latest.get(event.file)
        if latest is not None and latest.trace.request != event.request:
            event.reason = "superseded"
        elif event.targets:
            self.hosts[event.host].pending.append(event)

    def _room(self, event: _Room) -> str:
        host = self.hosts[event.host]
        at = event.at_us
        host.room_us = None if host.waiting else at
        host.spare_bytes, host.charge_bytes = event.spare_bytes, event.charge_bytes
        lease = host.running or (host.releasing if at < host.release_us else None)
        if lease is not None and event.spare_bytes < event.charge_bytes + lease.charge_bytes:
            host.room_us = None
            self._stop(host, at, "pre-claim-memory-wait")
            host.preclaim_release[event.worker] = host.release_us
        return event.host

    def _exit(self, event: _Exit) -> str:
        host = self.hosts[event.host]
        host.idle.pop(event.worker, None)
        if host.running and host.running.preparation.worker == event.worker:
            self._stop(host, event.at_us, event.event)
        return event.host

    def _step(self, at: int, event: _Event) -> str | None:
        match event:
            case _Ready():
                self._ready(event)
                return None
            case _Mark():
                return self._mark(at, event)
            case _Request() | _Grant() | _Transition():
                return self._reservation(at, event)
            case _Preparation():
                self._offer(event)
                return event.host
            case _Room():
                return self._room(event)
            case _Exit():
                return self._exit(event)
            case _Wake():
                host = self.hosts[event.host]
                if host.running is not None and at >= host.running.ends_us:
                    self._stop(host, at, "finished")
                return event.host

    def _from_checked(self, checked: _Checked) -> _Preparation | None:
        span = self.trace.claims.get(checked.attempt)
        if span is None or span.claim is None or not span.claim.recheck or span.claim.file is None:
            return None
        targets: list[_Target] = []
        if not checked.prefix_complete:
            reason = "no-replay-origin"
        else:
            rows: list[_Declaration] = []
            chunks = self.trace.chunks.get((checked.attempt, checked.generation), {})
            while chunk := chunks.get(len(rows)):
                rows.extend(chunk)
            reason = "incomplete-declarations"
            if len(rows) == checked.declarations:
                targets = _targets(rows)
                reason = "not-started" if targets else "no-targets"
        return _Preparation(
            host=span.host,
            request=span.claim.request,
            attempt=checked.attempt,
            file=span.claim.file,
            eligible_us=checked.at_us,
            reason=reason,
            targets=targets,
        )

    def _candidates(self) -> None:
        for checked in self.trace.checked.values():
            preparation = self._from_checked(checked)
            if preparation is not None:
                self.preparations.append(preparation)
                self.trace.push(checked.at_us, preparation)
        known = {candidate.attempt for candidate in self.preparations}
        for attempt, span in self.trace.claims.items():
            claim = span.claim
            if claim is not None and claim.recheck and claim.file is not None and attempt not in known:
                self.preparations.append(
                    _Preparation(
                        host=span.host,
                        request=claim.request,
                        attempt=attempt,
                        file=claim.file,
                        eligible_us=span.end_us,
                        reason="missing-checked-record",
                        targets=[],
                    )
                )

    def _advance(self, at: int, event: _Event) -> None:
        hosts: set[str] = set()
        while True:
            if (name := self._step(at, event)) is not None:
                hosts.add(name)
            if not self.trace.events or self.trace.events[0][0] != at:
                break
            _, _, _, event = heappop(self.trace.events)
        for name in sorted(hosts):
            host = self.hosts[name]
            if host.running and host.running.preparation.worker not in host.idle:
                self._stop(host, at, "idle-ended")
            self._start(at, name, host)

    def run(self) -> None:
        self._candidates()
        heapify(self.trace.events)
        while self.trace.events:
            at, _, _, event = heappop(self.trace.events)
            if at >= self.until_us:
                break
            self._advance(at, event)
        for host in self.hosts.values():
            self._stop(host, self.until_us, "window-end")


def replay(
    lines: Iterable[str],
    *,
    since_us: int,
    until_us: int,
    save_us: int,
    reclaim_us: int,
) -> _Report:
    trace = _Trace(lines)
    simulation = _Replay(trace, until_us, save_us, reclaim_us)
    simulation.run()
    preparations = [
        prep
        for prep in simulation.preparations
        if prep.eligible_us < until_us and (prep.eligible_us >= since_us or (prep.stopped_us or 0) >= since_us)
    ]
    affected_hosts = {prep.host for prep in preparations if prep.started_us is not None}
    return _Report(
        since_us=since_us,
        until_us=until_us,
        save_us=save_us,
        reclaim_us=reclaim_us,
        hosts=sorted(trace.hosts),
        preparations=sorted(preparations, key=lambda prep: (prep.eligible_us, prep.attempt)),
        foreground=[
            item
            for item in simulation.foreground
            if item.host in affected_hosts and since_us <= (item.granted_us or item.requested_us) < until_us
        ],
        claims_missing_timing=sum(span.claim is None for span in trace.claims.values()),
        orphan_reservations=sum(request.attempt not in trace.claims for request in trace.reservations.values()),
        incomplete_reservations=sum(request not in trace.terminal for request in trace.reservations),
    )


def _time(text: str) -> int:
    time = datetime.fromisoformat(text)
    if time.tzinfo is None:
        raise argparse.ArgumentTypeError("timestamp must include its UTC offset")
    return round(time.timestamp() * 1_000_000)


class _Args(argparse.Namespace):
    logs: list[Path]
    since: int
    until: int
    save_us: int
    reclaim_us: int


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="*", type=Path, help="worker logs, or stdin when omitted")
    parser.add_argument("--since", required=True, type=_time)
    parser.add_argument("--until", required=True, type=_time)
    parser.add_argument("--save-us", required=True, type=int, help="assumed duration of a context save")
    parser.add_argument("--reclaim-us", required=True, type=int, help="assumed process kill and lease release latency")
    args = _Args()
    parser.parse_args(namespace=args)
    if args.since >= args.until or min(args.save_us, args.reclaim_us) < 0:
        parser.error("expected an increasing time window and nonnegative save and reclaim durations")

    def lines() -> Iterable[str]:
        if not args.logs:
            yield from sys.stdin
        for path in args.logs:
            with path.open() as stream:
                yield from stream

    report = replay(lines(), since_us=args.since, until_us=args.until, save_us=args.save_us, reclaim_us=args.reclaim_us)
    print(report.model_dump_json())


if __name__ == "__main__":
    main()
