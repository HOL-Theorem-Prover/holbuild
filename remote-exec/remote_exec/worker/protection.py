import json
import math
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.request
from typing import Any

# ECS can refuse renewals during scale-in. By default the existing window must outlast the action.
PROTECTION_MINUTES = 180
# Heartbeats renew it, every third of the coordinator's lease (120 s by default), so it must outlast the lease.
MIN_PROTECTION_MINUTES = 5
MAX_PROTECTION_MINUTES = 2880  # ECS's limit on ExpiresInMinutes


class ProtectionRefused(Exception):
    """The ECS agent replied that it did not apply the request."""


class Protection:
    def __init__(self, command: str | None, ecs_agent_uri: str | None, *, minutes: int = PROTECTION_MINUTES) -> None:
        self.command = command
        self.ecs_agent_uri = ecs_agent_uri
        self.minutes = minutes
        # A failed clear or unanswered enable can leave the task's protection unknown.
        self.on: bool | None = False
        self.blocked = False
        self.since = 0.0
        self.until = math.inf
        self.spells = command is None and ecs_agent_uri is not None

    def reacquire(self) -> bool:
        """After a deployment refusal, require a clear and a fresh grant before claiming."""
        if self.blocked and self.on is not False:
            return False
        if not self.set(enabled=True, timeout=5) or (self.blocked and self.on is not True):
            return False
        self.blocked = False
        return True

    def set(self, *, enabled: bool, timeout: float = 30) -> bool:
        """Return False only when ECS refuses to enable protection and no live window remains."""
        if self.command is None and self.ecs_agent_uri is None:
            return True
        if self.on and time.monotonic() >= self.until:
            self.on = False  # ECS let the window lapse while renewals were refused
        sent = time.monotonic()
        try:
            if self.command is not None:
                subprocess.run([*shlex.split(self.command), "on" if enabled else "off"], check=True, timeout=timeout)
            elif self.ecs_agent_uri is not None:
                body: dict[str, Any] = {"ProtectionEnabled": enabled}
                if enabled:
                    body["ExpiresInMinutes"] = self.minutes
                request = urllib.request.Request(
                    self.ecs_agent_uri + "/task-protection/v1/state",
                    data=json.dumps(body).encode(),
                    method="PUT",
                    headers={"Content-Type": "application/json"},
                )
                try:
                    with urllib.request.urlopen(request, timeout=timeout) as response:
                        payload = json.load(response)
                except urllib.error.HTTPError as error:
                    payload = json.load(error)  # the agent's failure or error object
                    payload.setdefault("error", str(error))
                if failure := payload.get("failure") or payload.get("error"):
                    if self.on and time.monotonic() >= self.until:
                        self.on = False  # the window lapsed while this renewal was in flight
                    match failure:
                        case {"Reason": "DEPLOYMENT_BLOCKED"} if enabled:
                            self.blocked = True
                            if not self.on:
                                print(f"ECS refused scale-in protection: {failure}", file=sys.stderr)
                                return False
                    raise ProtectionRefused(str(failure))
        except Exception as error:  # noqa: BLE001  # protection is best effort and must never stop an action
            print(f"setting scale-in protection to {enabled} failed: {error}", file=sys.stderr)
            if not enabled or (not self.on and not isinstance(error, ProtectionRefused)):
                if enabled:
                    if self.on is False:
                        self.since = sent
                    self.until = sent + self.minutes * 60 if self.command is None else math.inf
                self.on = None
            return True
        if enabled and self.on is False:
            self.since = sent
        if enabled and self.command is None:
            self.until = sent + self.minutes * 60
        self.on = enabled
        return True
