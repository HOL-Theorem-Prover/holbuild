"""Repeated run-theory checks of one theory, driven as a caller of the machine interface does."""

import hashlib
import json
import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

from machine_plan import load_plan

# The suite saves a state after every declaration, unlike a caller's checks.
ENV = {name: value for name, value in os.environ.items() if name != "HOLBUILD_CHECKPOINT_EVERY_CONTEXT"}


@dataclass(frozen=True)
class Project:
    binary: str
    work: Path
    holdir: str
    theory: str

    @property
    def script(self):
        return Path(f"src/{self.theory}Script.sml")

    def command(self, *args):
        return [self.binary, "--cache-dir", str(self.work / "cache"), *args]


def answer(verdict):
    return {field: verdict[field] for field in ("ok", "failure", "detail", "probe_points")}


class Session:
    """One theory's checks, each a saved run once the first has written the dependency index."""

    def __init__(self, project, name, *flags):
        self.project = project
        self.dir = project.work / name
        self.dir.mkdir()
        self.states = self.dir / "states"
        self.flags = flags
        self.checked = None
        self.saved = None

    def plan(self, *flags):
        table = self.dir / "plan-deps"
        loads = self.dir / "load-index"
        plan = load_plan(subprocess.check_output(
            self.project.command("plan", "--json", *self.flags, *flags, "--plan-deps-out", str(table),
                                 "--load-index-out", str(loads), f"{self.project.theory}Theory"), env=ENV))
        node, = (node for node in plan["nodes"] if node["target"])
        return node, plan["plan_deps_key"]

    def run_command(self, descriptor):
        file = self.dir / "descriptor"
        file.write_text(descriptor)
        return ["run-theory", "--event-fd", "1", "--holdir", self.project.holdir, "--descriptor", str(file),
                "--session-checkpoints", str(self.states), "--cone-index-dir", str(self.dir / "cones"),
                "--load-index", str(self.dir / "load-index"), "--plan-deps", str(self.dir / "plan-deps")]

    def saved_command(self, descriptor):
        return [*self.run_command(descriptor), "--deps-output-key", self.saved]

    def edit_flags(self):
        return ["--edit-base-sha", hashlib.sha256(self.checked.encode()).hexdigest()]

    def start(self, *args, **options):
        return subprocess.Popen(self.project.command(*args), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=ENV, start_new_session=True, **options)

    def finish(self, process, expected=0):
        out, log = process.communicate(timeout=60)
        events = [json.loads(line) for line in out.splitlines()]
        assert process.returncode == expected, (process.returncode, events, log)
        return events

    def run(self, *args, expected=0):
        return self.finish(self.start(*args), expected)

    def check(self, text, expected=0):
        # Its own text keeps another session's result from answering the check.
        text += f"\n(* {self.dir.name} *)\n"
        self.project.script.write_text(text)
        node, plan_deps = self.plan()
        if self.saved is None:
            command = [*self.run_command(node["descriptor"]), "--plan-deps-key", plan_deps, "--write-cone-index"]
        else:
            command = [*self.saved_command(node["descriptor"]), *self.edit_flags()]
        events = self.run(*command, expected=expected)
        for event in events:
            if event["type"] == "cone_index":
                self.saved = event["deps_output_key"]
        self.checked = text
        verdict, = (event for event in events if event["type"] == "verdict")
        return verdict
