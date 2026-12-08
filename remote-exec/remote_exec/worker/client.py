import http.client
import itertools
import json
import sys
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from typing import Any

from remote_exec.membership import REFRESH_SECONDS, Membership

from remote_exec.memory_shadow import StartSample

from .lifecycle import Drain, DrainStopped
from .telemetry import HostTelemetry, Phases


# Allow the coordinator time to wait for a database connection and finish an accepted request.
REQUEST_TIMEOUT_S = 15.0
COORDINATOR_ERRORS = (OSError, RuntimeError, http.client.HTTPException, ValueError)
COMPLETE_RETRY_DELAYS = (1.0, 2.0, 4.0, 8.0)


@dataclass(frozen=True, slots=True, kw_only=True)
class ClaimResult:
    action: dict[str, Any] | None = None
    timed_out: bool = False


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuses redirects, which would send the worker token to wherever they point."""

    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


class Coordinator:
    opener = urllib.request.build_opener(NoRedirect)

    def __init__(
        self, url: str, token: str, host: HostTelemetry | None = None, drain: Drain | None = None,
        *, load_ahead: bool = False,
    ) -> None:
        self.url = url.rstrip("/")
        self.token = token
        self.host = host
        self.drain = drain or Drain()
        self.load_ahead = load_ahead
        # This On-Demand host fills after Spot and should empty on an idle claim.
        self.spilled = False

    def post(self, path: str, body: bytes, content_type: str, timeout: float = 30) -> tuple[int, Any]:
        request = urllib.request.Request(
            self.url + path,
            data=body,
            method="POST",
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": content_type},
        )
        try:
            if path == "/v1/work/claim":
                with self.drain.interruptible():
                    response = self.opener.open(request, timeout=timeout)
            else:
                response = self.opener.open(request, timeout=timeout)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            # Long-poll timeout applies to headers only; a partially sent claim must not strand shutdown.
            http_response = response.fp if isinstance(response, urllib.error.HTTPError) else response
            http_response.fp.raw._sock.settimeout(min(timeout, 5))
            payload = response.read()
            if isinstance(response, urllib.error.HTTPError):
                return response.code, payload.decode(errors="replace")
            if path == "/v1/work/claim":
                self.spilled = response.headers.get("Holbuild-Spilled") == "1"
            return response.status, json.loads(payload) if payload else None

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

    def report(self, tiers: list[str], worker: str) -> None:
        body = {"tier": tiers[0], "also_claim": tiers[1:], "worker": worker}
        status, response = self.post_reporting("/v1/work/report", body, timeout=REQUEST_TIMEOUT_S)
        if status not in (204, 404):
            raise RuntimeError(f"host report answered {status}: {response}")

    def heartbeat(self, token: str) -> bool:
        status, body = self.post_reporting(f"/v1/work/{token}/heartbeat", {}, timeout=REQUEST_TIMEOUT_S)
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
