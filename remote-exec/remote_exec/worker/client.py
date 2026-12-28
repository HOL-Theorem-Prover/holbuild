import asyncio
import contextlib
import http.client
import itertools
import json
import math
import select
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from base64 import b64encode
from collections.abc import Callable
from dataclasses import dataclass
from email.message import Message
from typing import IO, cast, override
from uuid import UUID

from remote_exec.call_work import CallClaim, ClaimTrace, FinishOutcome, FrameKind, PreparationUpdate
from remote_exec.call_work import JsonValue as _JSON
from remote_exec.formats import AheadParent, DepsHeapReport, FormatError, InlineBlob, ProofSource, WorkerKind
from remote_exec.membership import REFRESH_SECONDS, Membership
from remote_exec.memory_shadow import StartSample

from .lifecycle import Drain, DrainStopped
from .telemetry import HostReport, HostTelemetry, Phases

__all__ = ["COORDINATOR_ERRORS", "Claim", "ClaimResult", "Coordinator", "refresh_cache_members"]


# Allow the coordinator time to wait for a database connection and finish an accepted request.
REQUEST_TIMEOUT_S = 15.0
COORDINATOR_ERRORS = (OSError, RuntimeError, http.client.HTTPException, ValueError)
COMPLETE_RETRY_DELAYS = (1.0, 2.0, 4.0, 8.0)
# Under the coordinator's 5 s keep-alive, so a kept connection is rarely closed under a request.
IDLE_S = 4.0
MAX_IDLE = 4


def _optional[T](fields: dict[str, _JSON], name: str, kind: type[T]) -> T | None:
    value = fields.get(name)
    if value is None:
        return None
    if isinstance(value, kind) and (kind is not int or type(value) is int):
        return value
    raise FormatError(f"bad claim {name}: expected {kind.__name__}, got {value!r}")


def _parents(value: _JSON) -> tuple[AheadParent, ...]:
    if not isinstance(value, list):
        raise FormatError("claim ahead_parents must be a list")
    parents: list[AheadParent] = []
    for item in value:
        match item:
            case {"input_key": str(key), "spec_sha256": str(spec)}:
                parents.append(AheadParent(key, spec))
            case _:
                raise FormatError("bad claim ahead parent")
    return tuple(parents)


def _inline(value: _JSON) -> tuple[InlineBlob, ...]:
    if not isinstance(value, list):
        return ()
    blobs: list[InlineBlob] = []
    for item in value:
        match item:
            case {"sha256": str(sha256), "hex": str(content)}:
                try:
                    blobs.append(InlineBlob.from_hex(sha256, content))
                    continue
                except FormatError:
                    pass
            case _:
                pass
        print("ignoring an inline file that does not match its digest", file=sys.stderr)
    return tuple(blobs)


@dataclass(frozen=True, slots=True, kw_only=True)
class Claim:
    attempt_token: str
    spec_sha256: str
    input_key: str
    theory: str
    lease_s: float
    batch_id: str | None = None
    max_heap_mb: int | None = None
    ahead_parents: tuple[AheadParent, ...] = ()
    pipeline: bool = False
    last_host: bool = False
    checkout: str | None = None
    inline: tuple[InlineBlob, ...] = ()
    trace: ClaimTrace | None = None

    @classmethod
    def from_wire(cls, value: _JSON) -> "Claim":
        match value:
            case {
                "attempt_token": str(token),
                "spec_sha256": str(spec),
                "input_key": str(key),
                "theory": str(theory),
                "lease_s": (int() | float()) as lease_s,
            } as fields if type(lease_s) is not bool and 0 < lease_s < math.inf:
                return cls(
                    attempt_token=token,
                    spec_sha256=spec,
                    input_key=key,
                    theory=theory,
                    lease_s=lease_s,
                    batch_id=_optional(fields, "batch_id", str),
                    max_heap_mb=_optional(fields, "max_heap_mb", int),
                    ahead_parents=_parents(fields["ahead_parents"]) if "ahead_parents" in fields else (),
                    pipeline=_optional(fields, "pipeline", bool) is True,
                    last_host=_optional(fields, "last_host", bool) is True,
                    checkout=_optional(fields, "checkout", str),
                    inline=_inline(fields["inline"]) if "inline" in fields else (),
                    trace=ClaimTrace.from_wire(fields),
                )
            case _:
                raise FormatError("bad claim: expected action identity and a positive lease duration")


@dataclass(frozen=True, slots=True, kw_only=True)
class ClaimResult:
    action: Claim | None = None
    call: CallClaim | None = None
    timed_out: bool = False


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    @override
    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: IO[bytes],
        code: int,
        msg: str,
        headers: Message,
        newurl: str,
    ) -> None:
        return None


class _HTTPConnection(http.client.HTTPConnection):
    @override
    def getresponse(self) -> http.client.HTTPResponse:
        sock = self.sock
        response = super().getresponse()
        # A Connection: close response keeps the socket even after getresponse detaches it.
        try:
            if sock is not None and not response.isclosed() and isinstance(self.timeout, int | float):
                sock.settimeout(min(self.timeout, 5))
        except BaseException:
            response.close()
            raise
        return response


class _HTTPSConnection(http.client.HTTPSConnection, _HTTPConnection):
    pass


class _ProxyHTTPHandler(urllib.request.HTTPHandler, urllib.request.HTTPSHandler):
    @override
    def http_open(self, req: urllib.request.Request) -> http.client.HTTPResponse:
        return self.do_open(_HTTPConnection, req)

    @override
    def https_open(self, req: urllib.request.Request) -> http.client.HTTPResponse:
        return self.do_open(_HTTPSConnection, req)


@dataclass(frozen=True)
class _CallFrame:
    kind: FrameKind
    content: str


@dataclass(frozen=True)
class _BuildScanFrame:
    source: ProofSource
    frame: _CallFrame


@dataclass(frozen=True)
class _CallFinish:
    outcome: FinishOutcome
    replayed: bool
    saved: bool
    phase_ms: dict[str, int] | None
    detail: str | None
    preparation: PreparationUpdate | None


@dataclass(frozen=True)
class _PinQuery:
    call_ids: list[str]


@dataclass(frozen=True, slots=True)
class _Reply:
    status: int
    body: _JSON


@dataclass(frozen=True)
class _Host:
    id: str
    rank: int


@dataclass(frozen=True, kw_only=True)
class _WorkerReport:
    tier: str
    also_claim: list[str]
    worker: str
    host: HostReport | _Host | None
    kind: WorkerKind
    host_workers: int | None


@dataclass(frozen=True, kw_only=True)
class _ClaimRequest(_WorkerReport):
    wait_s: float
    phases: dict[str, float]
    accept_calls: bool
    accept_edits: bool
    accept_goal_differences: bool


@dataclass(frozen=True, kw_only=True)
class _AheadClaimRequest(_ClaimRequest):
    ahead: bool = True


@dataclass(frozen=True, kw_only=True)
class _IdleReport(_WorkerReport):
    draining: bool
    idle: bool


@dataclass(frozen=True)
class _HostReport:
    host: HostReport | _Host | None


@dataclass(frozen=True)
class _Heartbeat(_HostReport):
    draining: bool
    deps_heap: DepsHeapReport | None = None


@dataclass(frozen=True)
class _Published:
    ok: bool


@dataclass(frozen=True, slots=True)
class _Idle:
    connection: http.client.HTTPConnection
    since: float


def _stale(sock: socket.socket) -> bool:
    """Whether the coordinator closed the connection or sent something unasked."""
    if isinstance(sock, ssl.SSLSocket) and sock.pending() > 0:
        return True
    poller = select.poll()
    poller.register(sock, select.POLLIN)
    return bool(poller.poll(0))


class _Connections:
    """Coordinator connections kept open between requests, one request at a time on each."""

    def __init__(self, url: urllib.parse.SplitResult) -> None:
        self.connection = _HTTPSConnection if url.scheme == "https" else _HTTPConnection
        self.netloc = url.netloc
        self.idle: list[_Idle] = []
        self.lock = threading.Lock()

    def take(self, timeout: float) -> http.client.HTTPConnection:
        now = time.monotonic()
        with self.lock:
            while self.idle:
                idle = self.idle.pop()
                if now - idle.since < IDLE_S and idle.connection.sock is not None and not _stale(idle.connection.sock):
                    idle.connection.timeout = timeout
                    idle.connection.sock.settimeout(timeout)
                    return idle.connection
                idle.connection.close()
        return self.connection(self.netloc, timeout=timeout)

    def give_back(self, connection: http.client.HTTPConnection) -> None:
        with self.lock:
            if len(self.idle) < MAX_IDLE:
                self.idle.append(_Idle(connection, time.monotonic()))
                return
        connection.close()

    def close(self) -> None:
        with self.lock:
            for idle in self.idle:
                idle.connection.close()
            self.idle.clear()


class Coordinator:
    def __init__(
        self,
        url: str,
        token: str,
        host: HostTelemetry | None = None,
        drain: Drain | None = None,
        *,
        load_ahead: bool = False,
        host_workers: int | None = None,
        kind: WorkerKind = "ordinary",
    ) -> None:
        self.url = url.rstrip("/")
        self.token = token
        parts = urllib.parse.urlsplit(self.url)
        self.path = parts.path
        # Behind a proxy, urllib's opener sends every request as before.
        direct = parts.scheme not in urllib.request.getproxies() or urllib.request.proxy_bypass(parts.netloc)
        self._connections = _Connections(parts) if direct else None
        self.opener = urllib.request.build_opener(_NoRedirect, _ProxyHTTPHandler)
        self.host = host
        self.drain = drain or Drain()
        self.load_ahead = load_ahead
        self.host_workers = host_workers
        self.kind: WorkerKind = kind
        # This On-Demand host fills after Spot and should empty on an idle claim.
        self.spilled = False

    def _post(self, path: str, body: bytes, content_type: str, timeout: float, *, draining: bool = False) -> _Reply:
        headers = {"Authorization": f"Bearer {self.token}", "Content-Type": content_type}
        if draining:
            headers["Holbuild-Draining"] = "1"
        claim = path == "/v1/work/claim"
        interruptible = (
            self.drain.interruptible() if claim or path == "/v1/call-work/claim" else contextlib.nullcontext()
        )
        if self._connections is None:
            request = urllib.request.Request(self.url + path, data=body, method="POST", headers=headers)
            try:
                with interruptible:
                    response = cast(http.client.HTTPResponse, self.opener.open(request, timeout=timeout))
            except urllib.error.HTTPError as error:
                with error:
                    return _Reply(error.code, error.read().decode(errors="replace"))
            with response:
                return self._answer(response, claim=claim)
        connection = self._connections.take(timeout)
        try:
            with interruptible:
                connection.request("POST", self.path + path, body, headers)
                response = connection.getresponse()
            with response:
                reply = self._answer(response, claim=claim)
        except BaseException:
            connection.close()
            raise
        if response.will_close:
            connection.close()
        else:
            self._connections.give_back(connection)
        return reply

    def _answer(self, response: http.client.HTTPResponse, *, claim: bool) -> _Reply:
        payload = response.read()
        if not 200 <= response.status < 300:
            return _Reply(response.status, payload.decode(errors="replace"))
        if claim:
            self.spilled = response.headers.get("Holbuild-Spilled") == "1"
        return _Reply(response.status, cast(_JSON, json.loads(payload)) if payload else None)

    def close(self) -> None:
        if self._connections is not None:
            self._connections.close()

    def _host_report(self, *, for_call: bool = False) -> HostReport | _Host | None:
        # The coordinator can still quarantine and pack by id and rank without a sample.
        if self.host is None:
            return None
        return self.host.report(for_call=for_call) or _Host(self.host.id, self.host.rank)

    def _post_json(
        self,
        path: str,
        body: _WorkerReport | _HostReport | _Published | _CallFrame | _BuildScanFrame | _CallFinish | _PinQuery,
        timeout: float,
    ) -> _Reply:
        return self._post(path, json.dumps(body, default=vars).encode(), "application/json", timeout)

    def claim(self, tiers: list[str], worker: str, wait_s: float, phases: Phases) -> ClaimResult:
        report = phases.take()
        self.spilled = False
        accept_calls = self.host is not None and "standard" in tiers
        try:
            with phases.timed("claim"):
                request = _AheadClaimRequest if self.load_ahead else _ClaimRequest
                body = request(
                    tier=tiers[0],
                    also_claim=tiers[1:],
                    worker=worker,
                    wait_s=wait_s,
                    phases=report,
                    kind=self.kind,
                    host_workers=self.host_workers,
                    host=self._host_report(for_call=accept_calls),
                    accept_calls=accept_calls,
                    accept_edits=accept_calls,
                    accept_goal_differences=accept_calls,
                )
                reply = self._post_json("/v1/work/claim", body, 30 + wait_s)
        except COORDINATOR_ERRORS as error:
            phases.put_back(report)
            print(f"claim failed: {error}", file=sys.stderr)
            return ClaimResult()
        except DrainStopped:
            return ClaimResult()
        if reply.status == 204:
            return ClaimResult(timed_out=True)
        if reply.status == 200:
            try:
                match reply.body:
                    case {"call_id": str()} if accept_calls:
                        return ClaimResult(call=CallClaim.from_wire(reply.body))
                    case _:
                        return ClaimResult(action=Claim.from_wire(reply.body))
            except ValueError as error:
                print(f"claim failed: {error}", file=sys.stderr)
        else:
            print(f"claim failed: claim answered {reply.status}: {reply.body}", file=sys.stderr)
        return ClaimResult()

    def heartbeat_call(self, claim: CallClaim, *, draining: bool) -> bool | None:
        reply = self._post_json(
            f"/v1/call-work/{claim.call_id}/{claim.attempt_token}/heartbeat",
            _Heartbeat(self._host_report(), draining),
            REQUEST_TIMEOUT_S,
        )
        if reply.status == 409:
            return None
        if reply.status != 200:
            raise RuntimeError(f"call heartbeat answered HTTP {reply.status}")
        match reply.body:
            case {"stop": bool(stop)}:
                return stop
            case _:
                raise FormatError("invalid call heartbeat response")

    @staticmethod
    def _call_frame_path(claim: CallClaim, seq: int) -> str:
        return f"/v1/call-work/{claim.call_id}/{claim.attempt_token}/frames/{seq}"

    @staticmethod
    def _call_frame_accepted(reply: _Reply) -> bool:
        if 400 <= reply.status < 500 and reply.status != 429:
            return False
        if reply.status != 200:
            raise RuntimeError(f"call frame answered HTTP {reply.status}")
        match reply.body:
            case {"cursor": int(cursor)} if type(cursor) is int and cursor > 0:
                return True
            case _:
                raise FormatError("invalid call frame acknowledgement")

    def call_frame(self, claim: CallClaim, seq: int, kind: FrameKind, content: bytes, timeout: float) -> bool:
        reply = self._post_json(
            self._call_frame_path(claim, seq), _CallFrame(kind, b64encode(content).decode("ascii")), timeout
        )
        return self._call_frame_accepted(reply)

    def call_optional_frame(self, claim: CallClaim, seq: int, content: bytes, deadline: float) -> bool:
        loop = asyncio.new_event_loop()
        try:
            return loop.run_until_complete(self._post_optional_frame(claim, seq, content, deadline))
        finally:
            # Cancelling a DNS wait should not make us join its resolver thread.
            loop.close()

    async def _post_optional_frame(self, claim: CallClaim, seq: int, content: bytes, deadline: float) -> bool:
        # Native worker fixtures use the ordinary transport with only the standard library.
        import httpx

        try:
            async with asyncio.timeout(max(0, deadline - time.monotonic())):
                if time.monotonic() >= deadline:
                    return False
                body = _CallFrame("saved", b64encode(content).decode("ascii"))
                async with httpx.AsyncClient(verify=ssl.create_default_context()) as client:
                    if time.monotonic() >= deadline:
                        return False
                    response = await client.post(
                        self.url + self._call_frame_path(claim, seq),
                        content=json.dumps(body, default=vars).encode(),
                        headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                    )
                return self._call_frame_accepted(
                    _Reply(response.status_code, cast(_JSON, response.json()) if response.status_code == 200 else None)
                )
        except (TimeoutError, httpx.HTTPError):
            return False

    def build_frame(
        self,
        claim: Claim,
        seq: int,
        source: ProofSource,
        kind: FrameKind,
        content: bytes,
        timeout: float,
    ) -> int:
        if claim.batch_id is None:
            raise FormatError("scanning build claim has no batch")
        reply = self._post_json(
            f"/v1/build-work/{claim.batch_id}/{claim.attempt_token}/frames/{seq}",
            _BuildScanFrame(source, _CallFrame(kind, b64encode(content).decode("ascii"))),
            timeout,
        )
        if 400 <= reply.status < 500 and reply.status != 429:
            return reply.status
        if reply.status != 200:
            raise RuntimeError(f"build frame answered HTTP {reply.status}")
        match reply.body:
            case {"cursor": int(cursor)} if type(cursor) is int and cursor > 0:
                return reply.status
            case _:
                raise FormatError("invalid build frame acknowledgement")

    def report_preparation(self, call_id: str, token: str, update: str, *, remaining: float | None = None) -> bool:
        reply = self._post(
            f"/v1/call-work/{call_id}/{token}/preparation",
            update.encode(),
            "application/json",
            2 if remaining is None else min(2, remaining),
        )
        if reply.status in (204, 404, 409, 410):
            return reply.status == 204
        raise RuntimeError(f"preparation report answered HTTP {reply.status}")

    def finish_call(
        self,
        claim: CallClaim,
        outcome: FinishOutcome,
        timeout: float,
        *,
        replayed: bool = False,
        saved: bool = False,
        phase_ms: dict[str, int] | None = None,
        detail: str | None = None,
        preparation: PreparationUpdate | None = None,
    ) -> None:
        reply = self._post_json(
            f"/v1/call-work/{claim.call_id}/{claim.attempt_token}/finish",
            _CallFinish(outcome, replayed, saved, phase_ms, detail, preparation),
            timeout,
        )
        if reply.status not in (200, 404):
            raise RuntimeError(f"call finish answered HTTP {reply.status}")

    def call_pins_to_release(self, call_ids: list[UUID]) -> list[UUID]:
        reply = self._post_json("/v1/call-work/pins", _PinQuery([str(call_id) for call_id in call_ids]), 2)
        if reply.status != 200:
            raise RuntimeError(f"call pin query answered HTTP {reply.status}")
        match reply.body:
            case {"release": list(released)}:
                result: list[UUID] = []
                for call_id in released:
                    if type(call_id) is not str:
                        raise FormatError("invalid call ID in pin query response")
                    result.append(UUID(call_id))
                return result
            case _:
                raise FormatError("invalid call pin query response")

    def report(self, tiers: list[str], worker: str, *, idle: bool = True) -> None:
        draining = self.drain.stop.is_set()
        body = _IdleReport(
            tier=tiers[0],
            also_claim=tiers[1:],
            worker=worker,
            kind=self.kind,
            host_workers=self.host_workers,
            host=self._host_report(),
            draining=draining,
            idle=idle,
        )
        reply = self._post_json("/v1/work/report", body, 2 if draining else REQUEST_TIMEOUT_S)
        if reply.status not in (204, 404):
            raise RuntimeError(f"host report answered {reply.status}: {reply.body}")

    def heartbeat(
        self,
        token: str,
        *,
        draining: bool | None = None,
        deps_heap: DepsHeapReport | None = None,
    ) -> bool:
        if draining is None:
            draining = self.drain.stop.is_set()
        reply = self._post_json(
            f"/v1/work/{token}/heartbeat",
            _Heartbeat(self._host_report(), draining, deps_heap),
            REQUEST_TIMEOUT_S,
        )
        if reply.status not in (200, 409):
            raise RuntimeError(f"heartbeat answered {reply.status}: {reply.body}")
        return reply.status == 200

    def _outline_failure(self, token: str, event: str) -> str | None:
        try:
            reply = self._post_json(
                f"/v1/work/{token}/{event}",
                _HostReport(self._host_report()),
                REQUEST_TIMEOUT_S,
            )
        except COORDINATOR_ERRORS as error:
            return f"could not report {event}: {error}"
        if reply.status in (204, 404, 405):
            return None
        return f"{event} report answered {reply.status}: {reply.body}"

    def outlined(self, token: str) -> None:
        if failure := self._outline_failure(token, "outlined"):
            print(failure, file=sys.stderr)

    def withdraw_outline(self, token: str, stop: threading.Event) -> None:
        delay = 5  # The coordinator asks for five seconds when the database is busy.
        while not stop.is_set():
            failure = self._outline_failure(token, "outline-withdrawn")
            if failure is None:
                return
            print(f"{failure}; retrying in {delay} s", file=sys.stderr)
            if stop.wait(delay):
                return
            delay = min(delay * 2, 20)

    def published(self, token: str, ok: bool) -> None:
        try:
            reply = self._post_json(f"/v1/work/{token}/published", _Published(ok), REQUEST_TIMEOUT_S)
        except COORDINATOR_ERRORS as error:
            print(f"could not report the upload's end: {error}", file=sys.stderr)
            return
        if reply.status not in (204, 404):
            print(f"upload report answered {reply.status}: {reply.body}", file=sys.stderr)

    def _completion_deadline(self, deadline: float) -> float:
        drain = self.drain.deadline
        return deadline if drain is None else min(deadline, drain + self.drain.publish_seconds + 7)

    def _complete_once(self, token: str, payload: str, timeout: float, *, retried: bool) -> bool | str | None:
        try:
            reply = self._post(
                f"/v1/work/{token}/complete",
                payload.encode(),
                "text/plain",
                timeout,
                draining=self.drain.stop.is_set(),
            )
        except COORDINATOR_ERRORS as error:
            return f"complete failed: {error}"
        if reply.status == 200:
            match reply.body:
                case {"applied": True}:
                    return True
                case {"applied": False}:
                    return False
                case _:
                    return None
        if reply.status == 409:
            print(f"result dropped as stale: {reply.body}", file=sys.stderr)
            # The first post may have committed before its response failed.
            return None if retried else False
        failure = f"complete answered {reply.status}: {reply.body}"
        if reply.status < 500:
            raise RuntimeError(failure)
        return failure

    def complete(
        self,
        token: str,
        record: str,
        retry_s: float,
        *,
        start_sample: StartSample | None = None,
        on_acknowledged: Callable[[bool], None] | None = None,
    ) -> bool:
        """Report a completion and return whether the coordinator applied the result."""
        # Retry outages only while the lease and drain deadlines permit it.
        deadline = time.monotonic() + retry_s
        delays = itertools.chain(COMPLETE_RETRY_DELAYS, itertools.repeat(COMPLETE_RETRY_DELAYS[-1]))
        for attempt, delay in enumerate(delays):
            payload = record if start_sample is None else start_sample.report(record, time.monotonic())
            timeout = min(REQUEST_TIMEOUT_S, max(0.1, self._completion_deadline(deadline) - time.monotonic()))
            outcome = self._complete_once(token, payload, timeout, retried=attempt > 0)
            if outcome is None:
                return False
            if isinstance(outcome, bool):
                if on_acknowledged is not None:
                    on_acknowledged(outcome)
                return outcome
            if time.monotonic() + delay > self._completion_deadline(deadline):
                raise RuntimeError(outcome)
            print(f"{outcome}; retrying in {delay:g} s", file=sys.stderr)
            if self.drain.stop.is_set():
                time.sleep(delay)
            else:
                self.drain.stop.wait(delay)
        raise AssertionError("completion retries ended")


def refresh_cache_members(coordinator: Coordinator, membership: Membership, url: str, now: float) -> list[str]:
    """Fetch one bounded, nonredirecting snapshot, retaining static cache access when discovery fails."""
    if now - membership.attempted >= REFRESH_SECONDS:
        membership.attempted = now
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {coordinator.token}"})
        try:
            with cast(http.client.HTTPResponse, coordinator.opener.open(request, timeout=5)) as response:
                data = response.read(16385)
                if response.status != 200 or len(data) > 16384:
                    raise ValueError("invalid cache membership response")
                membership.update(data.decode(), now, resolve=True)
        except (OSError, ValueError, http.client.HTTPException):
            pass
    return membership.current(now)
