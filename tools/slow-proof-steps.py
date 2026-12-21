#!/usr/bin/env python3
"""List half-budget proof steps from execution logs, preserving missing coverage."""

import argparse
import json
import re
import subprocess
import sys
import tempfile
from collections.abc import Iterable
from dataclasses import dataclass
from enum import Enum, auto
from pathlib import Path

JsonValue = str | int | float | bool | None | list["JsonValue"] | dict[str, "JsonValue"]


class LogAvailability(Enum):
    UNKNOWN = auto()
    MISSING = auto()


@dataclass(frozen=True)
class StoppedLog:
    digest: str


def optional_text(value: JsonValue, field: str) -> str | None:
    if value is None or isinstance(value, str):
        return value
    raise ValueError(f"{field}: expected a string or null, got {value!r}")


@dataclass(frozen=True)
class SavedAction:
    theory: str
    input_key: str
    state: str | None
    last_failure: str | None
    rebuilt: int | None
    log_sha256: str | None
    previous_execution_log: str | LogAvailability

    @classmethod
    def from_snapshot(
        cls, *, theory: JsonValue, input_key: JsonValue, state: JsonValue = None,
        last_failure: JsonValue = None, timings: JsonValue = None, log_sha256: JsonValue = None,
        previous_execution_log_sha256: JsonValue = None, previous_execution_log_missing: JsonValue = False,
        **_extra: JsonValue,
    ) -> "SavedAction":
        if not isinstance(theory, str) or not isinstance(input_key, str):
            raise ValueError("saved action requires string theory and input_key fields")
        match timings:
            case {"rebuilt": value} if type(value) is int:
                rebuilt = value
            case {"rebuilt": value}:
                raise ValueError(f"rebuilt: expected an integer, got {value!r}")
            case None | {}:
                rebuilt = None
            case _:
                raise ValueError(f"timings: expected an object or null, got {timings!r}")
        previous = optional_text(previous_execution_log_sha256, "previous_execution_log_sha256")
        history: str | LogAvailability
        match previous_execution_log_missing:
            case True if previous is None:
                history = LogAvailability.MISSING
            case False:
                history = previous if previous is not None else LogAvailability.UNKNOWN
            case _:
                raise ValueError("invalid previous_execution_log_missing for saved action")
        return cls(theory, input_key, optional_text(state, "state"), optional_text(last_failure, "last_failure"),
                   rebuilt, optional_text(log_sha256, "log_sha256"), history)

    def is_stopped(self) -> bool:
        if self.state == "cancelled":
            return True
        failure = self.last_failure
        return self.state == "failed" and failure is not None and (
            failure in ("deadline", "lease expired") or failure.startswith("lease expired ")
        )

    def execution_log(self) -> str | LogAvailability | StoppedLog:
        if self.is_stopped():
            if self.previous_execution_log is LogAvailability.UNKNOWN and self.log_sha256 is not None:
                return StoppedLog(self.log_sha256)
            return self.previous_execution_log
        if self.rebuilt == 0 and (self.state == "done" or (self.state == "failed" and self.last_failure is None)):
            return self.previous_execution_log
        if self.log_sha256 is not None:
            return self.log_sha256
        if self.state == "done" and self.rebuilt is None:
            return self.previous_execution_log
        if self.state == "failed":
            failure = self.last_failure
            if failure is not None:
                if failure == "cache-evicted":
                    return self.previous_execution_log
                return LogAvailability.MISSING
            if self.previous_execution_log is not LogAvailability.UNKNOWN:
                return self.previous_execution_log
        return LogAvailability.MISSING if self.rebuilt == 1 else LogAvailability.UNKNOWN


@dataclass(frozen=True)
class Step:
    theory: str
    theorem: str
    index: str
    kind: str
    status: str
    elapsed_ms: float
    limit_ms: float
    label: str


@dataclass
class Execution:
    name: str
    available: bool
    steps: list[Step]
    error: str | None = None


def parse_log(name: str, lines: Iterable[str]) -> Execution:
    result = Execution(name, False, [])
    for line in lines:
        if line.startswith("holbuild slow-proof-steps v1 coverage=executed limit_ms="):
            result.available = True
        if line.startswith("holbuild slow-proof-step\t"):
            _, theorem, index, kind, status, elapsed, limit, label = line.rstrip("\n").split("\t", 7)
            result.steps.append(Step(name, theorem, index, kind, status,
                                     float(elapsed), float(limit), label))
    return result


def read_log(name: str, path: Path) -> Execution:
    with path.open(encoding="utf-8", errors="replace") as log:
        return parse_log(name, log)


def saved_actions(path: Path) -> list[SavedAction]:
    match json.loads(path.read_text()):
        case {"state": str(state), "actions": list(actions)}:
            if state not in ("done", "failed", "cancelled"):
                raise ValueError(f"{path}: batch has not finished ({state})")
            return [SavedAction.from_snapshot(**action) for action in actions]
        case _:
            raise ValueError(f"{path}: invalid saved batch")


def read_batches(paths: list[Path], cache_url: str, curl_config: Path | None) -> list[Execution]:
    logs: dict[tuple[str, str], str | LogAvailability | StoppedLog] = {}
    for path in paths:
        for action in saved_actions(path):
            key = (action.theory, action.input_key)
            log = action.execution_log()
            if log is LogAvailability.UNKNOWN:
                logs.setdefault(key, log)
            elif isinstance(log, StoppedLog):
                previous = logs.get(key, LogAvailability.UNKNOWN)
                if previous is LogAvailability.UNKNOWN or isinstance(previous, StoppedLog):
                    logs[key] = log
            else:
                logs[key] = log
    return fetch_batch_logs(logs, cache_url, curl_config)


def fetch_batch_logs(
    logs: dict[tuple[str, str], str | LogAvailability | StoppedLog], cache_url: str, curl_config: Path | None,
) -> list[Execution]:
    results = []
    with tempfile.TemporaryDirectory(prefix="holbuild-step-logs-") as tmp:
        log_path = Path(tmp) / "build.log"
        for (name, key), log in logs.items():
            if isinstance(log, LogAvailability):
                results.append(Execution(f"{name}@{key}", False, []))
                continue
            sha = log.digest if isinstance(log, StoppedLog) else log
            if re.fullmatch(r"[0-9a-f]{64}", sha) is None:
                raise ValueError(f"{name}: invalid log_sha256")
            command = ["curl", "--fail", "--silent", "--show-error", "--max-time", "60"]
            if curl_config is not None:
                command += ["--config", str(curl_config)]
            command += ["--output", str(log_path), cache_url.rstrip("/") + "/cas/" + sha]
            fetched = subprocess.run(command, check=False, capture_output=True, text=True)
            if fetched.returncode:
                results.append(Execution(f"{name}@{key}", False, [],
                                         f"curl exited {fetched.returncode}: {fetched.stderr.strip()}"))
            else:
                results.append(read_log(f"{name}@{key}", log_path))
    return results


def report(executions: list[Execution]) -> None:
    steps = sorted((step for execution in executions for step in execution.steps),
                   key=lambda step: step.elapsed_ms, reverse=True)
    print("theory\ttheorem\tstep\tkind\tstatus\telapsed_ms\tlimit_ms\tlabel")
    for step in steps:
        print(f"{step.theory}\t{step.theorem}\t{step.index}\t{step.kind}\t{step.status}"
              f"\t{step.elapsed_ms:.3f}\t{step.limit_ms:.3f}\t{step.label}")
    for execution in executions:
        if not execution.available:
            reason = f" ({execution.error})" if execution.error else ""
            print(f"timings unavailable: {execution.name}{reason}", file=sys.stderr)
    covered = sum(execution.available for execution in executions)
    print(f"{len(steps)} recorded half-budget steps; {covered}/{len(executions)} logs instrumented; "
          "executed work only (checkpoint prefixes and pre-submission cache hits are not covered)",
          file=sys.stderr)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="*", help="explicit build.log files from an execution")
    parser.add_argument("--batch", type=Path, action="append", default=[], help="saved finished batch JSON (repeatable)")
    parser.add_argument("--cache-url", help="remote cache URL for batch log blobs")
    parser.add_argument("--curl-config", type=Path, help="curl config for the remote cache")
    args = parser.parse_args()
    if not args.logs and not args.batch:
        parser.error("provide build logs or --batch")
    if args.batch and not args.cache_url:
        parser.error("--batch requires --cache-url")
    try:
        executions = [read_log(str(path), path) for path in args.logs]
        if args.batch:
            executions += read_batches(args.batch, args.cache_url, args.curl_config)
        report(executions)
    except (OSError, ValueError, TypeError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
