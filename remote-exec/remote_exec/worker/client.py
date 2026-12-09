import contextlib
import http.client
import itertools
import json
import select
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import asdict, dataclass
from typing import Any

from remote_exec.formats import WorkerKind
from remote_exec.membership import REFRESH_SECONDS, Membership

from remote_exec.memory_shadow import StartSample

from .lifecycle import Drain, DrainStopped
from .telemetry import HostTelemetry, Phases


# Allow the coordinator time to wait for a database connection and finish an accepted request.
REQUEST_TIMEOUT_S = 15.0
COORDINATOR_ERRORS = (OSError, RuntimeError, http.client.HTTPException, ValueError)
COMPLETE_RETRY_DELAYS = (1.0, 2.0, 4.0, 8.0)
# Under the coordinator's 5 s keep-alive, so a kept connection is rarely closed under a request.
IDLE_S = 4.0
MAX_IDLE = 4


@dataclass(frozen=True, slots=True, kw_only=True)
class ClaimResult:
    action: dict[str, Any] | None = None
    timed_out: bool = False


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuses redirects, which would send the worker token to wherever they point."""

    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


@dataclass(frozen=True, slots=True)
class Idle:
    connection: http.client.HTTPConnection
    since: float


def _stale(sock: socket.socket) -> bool:
    """Whether the coordinator closed the connection or sent something unasked."""
    return (isinstance(sock, ssl.SSLSocket) and sock.pending() > 0) or bool(select.select([sock], [], [], 0)[0])


class Connections:
    """Coordinator connections kept open between requests, one request at a time on each."""

    def __init__(self, url: urllib.parse.SplitResult) -> None:
        self.connection = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
        self.netloc = url.netloc
        self.idle: list[Idle] = []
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
                self.idle.append(Idle(connection, time.monotonic()))
                return
        connection.close()

    def close(self) -> None:
        with self.lock:
            for idle in self.idle:
                idle.connection.close()
            self.idle.clear()


class Coordinator:
    opener = urllib.request.build_opener(NoRedirect)

    def __init__(
        self, url: str, token: str, host: HostTelemetry | None = None, drain: Drain | None = None,
        *, load_ahead: bool = False, host_workers: int | None = None, kind: WorkerKind = "ordinary",
    ) -> None:
        self.url = url.rstrip("/")
        self.token = token
        parts = urllib.parse.urlsplit(self.url)
        self.path = parts.path
        # Behind a proxy, urllib's opener sends every request as before.
        direct = parts.scheme not in urllib.request.getproxies() or urllib.request.proxy_bypass(parts.netloc)
        self.connections = Connections(parts) if direct else None
        self.host = host
        self.drain = drain or Drain()
        self.load_ahead = load_ahead
        self.host_workers = host_workers
        self.kind = kind
        # This On-Demand host fills after Spot and should empty on an idle claim.
        self.spilled = False

    def post(self, path: str, body: bytes, content_type: str, timeout: float = 30) -> tuple[int, Any]:
        headers = {"Authorization": f"Bearer {self.token}", "Content-Type": content_type}
        # Long-poll timeout applies to headers only; a partially sent claim must not strand shutdown.
        interruptible = self.drain.interruptible() if path == "/v1/work/claim" else contextlib.nullcontext()
        if self.connections is None:
            request = urllib.request.Request(self.url + path, data=body, method="POST", headers=headers)
            try:
                with interruptible:
                    response = self.opener.open(request, timeout=timeout)
            except urllib.error.HTTPError as error:
                response = error
            with response:
                http_response = response.fp if isinstance(response, urllib.error.HTTPError) else response
                http_response.fp.raw._sock.settimeout(min(timeout, 5))
                return self.answer(path, response.status, response.headers, response.read())
        connection = self.connections.take(timeout)
        try:
            with interruptible:
                connection.request("POST", self.path + path, body, headers)
                sock = connection.sock
                response = connection.getresponse()
            sock.settimeout(min(timeout, 5))
            payload = response.read()
        except BaseException:
            connection.close()
            raise
        if response.will_close:
            connection.close()
        else:
            self.connections.give_back(connection)
        return self.answer(path, response.status, response.headers, payload)

    def answer(self, path: str, status: int, headers: http.client.HTTPMessage, payload: bytes) -> tuple[int, Any]:
        if not 200 <= status < 300:
            return status, payload.decode(errors="replace")
        if path == "/v1/work/claim":
            self.spilled = headers.get("Holbuild-Spilled") == "1"
        return status, json.loads(payload) if payload else None

    def close(self) -> None:
        if self.connections is not None:
            self.connections.close()

    def post_reporting(self, path: str, body: dict[str, Any], timeout: float = 30) -> tuple[int, Any]:
        # The coordinator can still quarantine and pack by id and rank without a sample.
        host = None
        if self.host is not None:
            report = self.host.report()
            host = {"id": self.host.id, "rank": self.host.rank} if report is None else asdict(report)
        return self.post(path, json.dumps({**body, "host": host}).encode(), "application/json", timeout)

    def claim(self, tiers: list[str], worker: str, wait_s: float, phases: Phases) -> ClaimResult:
        report = phases.take()
        body = {
            "tier": tiers[0], "also_claim": tiers[1:], "worker": worker, "wait_s": wait_s, "phases": report,
            "kind": self.kind, "host_workers": self.host_workers,
        } | ({"ahead": True} if self.load_ahead else {})
        self.spilled = False
        try:
            with phases.timed("claim"):
                status, response = self.post_reporting("/v1/work/claim", body, 30 + wait_s)
                match status, response:
                    case 204, _:
                        return ClaimResult(timed_out=True)
                    case 200, {} as action:
                        return ClaimResult(action=action)
                print(f"claim failed: claim answered {status}: {response}", file=sys.stderr)
        except COORDINATOR_ERRORS as error:
            phases.put_back(report)
            print(f"claim failed: {error}", file=sys.stderr)
        except DrainStopped:
            pass
        return ClaimResult()

    def report(self, tiers: list[str], worker: str, *, idle: bool = True) -> None:
        draining = self.drain.stop.is_set()
        body = {
            "tier": tiers[0], "also_claim": tiers[1:], "worker": worker,
            "kind": self.kind, "host_workers": self.host_workers, "draining": draining, "idle": idle,
        }
        status, response = self.post_reporting("/v1/work/report", body, timeout=2 if draining else REQUEST_TIMEOUT_S)
        if status not in (204, 404):
            raise RuntimeError(f"host report answered {status}: {response}")

    def heartbeat(self, token: str, *, draining: bool | None = None) -> bool:
        if draining is None:
            draining = self.drain.stop.is_set()
        status, body = self.post_reporting(
            f"/v1/work/{token}/heartbeat", {"draining": draining}, timeout=REQUEST_TIMEOUT_S,
        )
        if status not in (200, 409):
            raise RuntimeError(f"heartbeat answered {status}: {body}")
        return status == 200

    def outlined(self, token: str) -> None:
        # An outline only lets children start early, so reporting is best effort.
        try:
            status, body = self.post_reporting(f"/v1/work/{token}/outlined", {}, timeout=REQUEST_TIMEOUT_S)
        except COORDINATOR_ERRORS as error:
            print(f"could not report the outline: {error}", file=sys.stderr)
            return
        if status not in (204, 404):
            print(f"outline report answered {status}: {body}", file=sys.stderr)

    def published(self, token: str, ok: bool) -> None:
        # If this report is lost, the coordinator releases the theory when its hold expires.
        try:
            status, body = self.post(
                f"/v1/work/{token}/published", json.dumps({"ok": ok}).encode(), "application/json", REQUEST_TIMEOUT_S
            )
        except COORDINATOR_ERRORS as error:
            print(f"could not report the upload's end: {error}", file=sys.stderr)
            return
        if status not in (204, 404):
            print(f"upload report answered {status}: {body}", file=sys.stderr)

    def complete(
        self, token: str, record: str, retry_s: float, *, start_sample: StartSample | None = None,
    ) -> None:
        # Retry outages only while the lease and drain deadlines permit it.
        deadline = time.monotonic() + retry_s
        delays = itertools.chain(COMPLETE_RETRY_DELAYS, itertools.repeat(COMPLETE_RETRY_DELAYS[-1]))
        while True:
            effective = deadline if self.drain.deadline is None else min(
                deadline, self.drain.deadline + self.drain.publish_seconds + 7
            )
            payload = record if start_sample is None else start_sample.report(record, time.monotonic())
            try:
                status, body = self.post(
                    f"/v1/work/{token}/complete", payload.encode(), "text/plain",
                    min(REQUEST_TIMEOUT_S, max(0.1, effective - time.monotonic())),
                )
            except COORDINATOR_ERRORS as error:
                status, body = None, error
            if status == 200:
                return
            if status == 409:
                print(f"result dropped as stale: {body}", file=sys.stderr)
                return
            failure = f"complete failed: {body}" if status is None else f"complete answered {status}: {body}"
            delay = next(delays)
            effective = deadline if self.drain.deadline is None else min(
                deadline, self.drain.deadline + self.drain.publish_seconds + 7
            )
            if (status is not None and status < 500) or time.monotonic() + delay > effective:
                raise RuntimeError(failure)
            print(f"{failure}; retrying in {delay:g} s", file=sys.stderr)
            if self.drain.stop.is_set():
                time.sleep(delay)
            else:
                self.drain.stop.wait(delay)


def refresh_cache_members(coordinator: Coordinator, membership: Membership, url: str, now: float) -> list[str]:
    """Fetch one bounded, nonredirecting snapshot, retaining static cache access when discovery fails."""
    if now - membership.attempted >= REFRESH_SECONDS:
        membership.attempted = now
        request = urllib.request.Request(url, headers={"Authorization": f"Bearer {coordinator.token}"})
        try:
            with coordinator.opener.open(request, timeout=5) as response:
                data = response.read(16385)
                if response.status != 200 or len(data) > 16384:
                    raise ValueError("invalid cache membership response")
                membership.update(data.decode(), now, resolve=True)
        except (OSError, ValueError, http.client.HTTPException):
            pass
    return membership.current(now)
