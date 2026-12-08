"""Run the signed check-worker replay sweep and record why it passes or stops."""

import argparse
import asyncio
import itertools
import json
import os
import subprocess
import sys
from pathlib import Path

from replay_checks import Arm
from replay_day import Day
from replay_report import recorded_memory, report
from recompute_room import recompute_room

__all__ = ["passes"]

WINDOWS = ("whole_day", "15_to_19_utc")
LENGTHS = (1.0, 1.2, 1.5)


def passes(runs: list[dict]) -> bool:
    return all(
        not run["unobserved"]
        and run["windows"][window]["miss_rate"] is not None
        and run["windows"][window]["miss_rate"] < 0.01
        for run in runs
        for window in WINDOWS
    )


def calibrated(recorded: dict, baseline: dict) -> bool:
    for window in WINDOWS:
        trace, simulated = recorded[window], baseline[window]
        for metric in ("miss_rate", "kept_saver_miss_share"):
            if (
                trace[metric] is None
                or simulated[metric] is None
                or abs(trace[metric] - simulated[metric]) > trace[metric] / 5
            ):
                return False
        for stat in ("median_seconds", "p90_seconds"):
            want, got = trace["recheck_wait"][stat], simulated["recheck_wait"][stat]
            if want is None or got is None or abs(want - got) > max(0.2, want / 5):
                return False
    return True


class Sweep:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.output = args.output
        self.output.mkdir(parents=True, exist_ok=True)
        self.runs: list[dict] = []

    async def run(self, arm: Arm) -> dict:
        name = f"div{arm.divisor}-n{arm.n}-turn{arm.turnaround}-x{arm.multiplier}-first{arm.first}"
        name += "-reload" if arm.reload else ""
        name += "-all-kept" if arm.all_kept else ""
        name += "-no-restart" if not arm.restart else ""
        path = self.output / f"{name}.json"
        command = [
            sys.executable,
            str(Path(__file__).with_name("replay_checks.py")),
            str(self.args.export),
            "--since",
            self.args.since.isoformat(),
            "--until",
            self.args.until.isoformat(),
            "--output",
            str(path),
            "--divisor",
            str(arm.divisor),
            "--n",
            str(arm.n),
            "--turnaround",
            str(arm.turnaround),
            "--multiplier",
            str(arm.multiplier),
            "--first",
            str(arm.first),
        ]
        for wanted, flag in ((arm.reload, "--reload"), (arm.all_kept, "--all-kept"), (not arm.restart, "--no-restart")):
            if wanted:
                command.append(flag)
        (self.output / f"{name}.command.json").write_text(json.dumps(command) + "\n")
        log_path = self.output / f"{name}.log"
        with log_path.open("w") as log:
            process = await asyncio.create_subprocess_exec(
                *command, stdout=log, stderr=subprocess.STDOUT, env=os.environ.copy()
            )
            if await process.wait():
                raise RuntimeError(f"replay {name} failed, see {log_path}")
        run = json.loads(path.read_text())
        self.runs.append(run)
        return run

    async def arm(self, divisor: int, n: int, turnaround: float, **overrides) -> list[dict]:
        return [await self.run(Arm(divisor, n, turnaround, multiplier, **overrides)) for multiplier in LENGTHS]

    def finish(self, status: str, **gate) -> None:
        (self.output / "gate.json").write_text(
            json.dumps(
                {
                    "status": status,
                    **gate,
                    "runs": [run["arm"] for run in self.runs],
                },
                indent=2,
            )
            + "\n"
        )
        if status != "passed":
            raise SystemExit(status)

    async def execute(self) -> None:
        day = Day.load(self.args.export, self.args.since, self.args.until)
        room = recompute_room(day.attempts, day.since, day.until)
        (self.output / "room.json").write_text(json.dumps(room.json(), indent=2, sort_keys=True) + "\n")
        if not room.matches_recording:
            self.finish("room_mismatch")
        trace = report(day, day.attempts)
        (self.output / "recorded-memory.json").write_text(json.dumps(recorded_memory(day), indent=2) + "\n")
        (self.output / "recorded.json").write_text(json.dumps(trace, indent=2, sort_keys=True) + "\n")
        checks = [
            b.row.check_mark
            for b in day.batches.values()
            if b.row.check_mark is not None and day.since <= b.row.created_at < day.until
        ]
        if not checks or checks.count("shape") / len(checks) >= 0.05:
            self.finish("check_marks")
        baseline = await self.run(Arm(restart=False))
        if baseline["unobserved"] or not calibrated(trace, baseline["windows"]):
            self.finish("baseline_mismatch")

        sweep = {}
        for divisor, n, turnaround in itertools.product((4, 16), (2, 3, 4), (0.5, 0)):
            sweep[divisor, n, turnaround] = await self.arm(divisor, n, turnaround)
        gated = {n: sweep[4, n, 0.5] for n in (2, 3)}
        smallest = next((n for n, runs in gated.items() if passes(runs)), None)
        if not passes(gated[3]):
            failed = [run for run in gated[3] if not passes([run])]
            if any(
                (causes := run["windows"][window]["misses"]) and max(causes, key=causes.get) == "target_down"
                for run in failed
                for window in WINDOWS
            ):
                await self.arm(4, 3, 0.5, first=2.0)
            reloaded = {n: await self.arm(4, n, 0.5, reload=True) for n in (2, 3)}
            if smallest is None and any(passes(runs) for runs in reloaded.values()):
                self.finish("reload_changes_gate")
            self.finish("n_3_failed")
        assert smallest is not None
        await self.arm(4, smallest, 0.5, reload=True)
        await self.run(Arm(4, smallest, 0.5, 2.0))
        await self.arm(4, smallest, 0.5, all_kept=True)
        for n in (2, 3, 4):
            for on, off in zip(gated[smallest], sweep[4, n, 0], strict=True):
                if all(
                    off["windows"][w]["miss_rate"] is not None
                    and off["windows"][w]["miss_rate"] < on["windows"][w]["miss_rate"]
                    for w in WINDOWS
                ):
                    self.finish("turnaround_off_beats_gate")
        self.finish("passed", selected_n=smallest)


def main() -> None:
    from datetime import datetime

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("--since", required=True, type=datetime.fromisoformat)
    parser.add_argument("--until", required=True, type=datetime.fromisoformat)
    parser.add_argument("--output", required=True, type=Path)
    asyncio.run(Sweep(parser.parse_args()).execute())


if __name__ == "__main__":
    main()
