import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from machine_plan import load_plan

binary = os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1])
work, holdir = Path(sys.argv[2]), sys.argv[3]
base = [binary, "--cache-dir", str(work / "cache")]
# The suite saves a state after every declaration, which leaves none to prepare.
env = {name: value for name, value in os.environ.items() if name != "HOLBUILD_CHECKPOINT_EVERY_CONTEXT"}
script = Path("src/StepsScript.sml")
HEADER = """Theory Steps
Ancestors bool

fun slow tac goal = (OS.Process.sleep (Time.fromMilliseconds 150); tac goal);
"""


def steps(**proofs):
    return HEADER + "".join(
        f"\nTheorem {name}: T\nProof\n  slow ({proofs.get(name, 'simp[]')})\nQED\n"
        for name in ("one", "two", "three", "four", "five", "six"))


def end(text, theorem):
    return text.index("QED", text.index(f"Theorem {theorem}:")) + len("QED")


class Session:
    """One theory's checks, each a saved run once the first has written the dependency index."""

    def __init__(self, name, *flags):
        self.dir = work / name
        self.dir.mkdir()
        self.states = self.dir / "states"
        self.flags = flags
        self.checked = None
        self.saved = None

    def descriptor(self):
        table = self.dir / "plan-deps"
        loads = self.dir / "load-index"
        plan = load_plan(subprocess.check_output(
            [*base, "plan", "--json", *self.flags, "--plan-deps-out", str(table), "--load-index-out", str(loads),
             "StepsTheory"], env=env))
        node, = (node for node in plan["nodes"] if node["target"])
        (self.dir / "descriptor").write_text(node["descriptor"])
        return ["run-theory", "--event-fd", "1", "--holdir", holdir, "--descriptor", str(self.dir / "descriptor"),
                "--load-index", str(loads), "--plan-deps", str(table), "--session-checkpoints", str(self.states),
                "--cone-index-dir", str(self.dir / "cones")], plan["plan_deps_key"]

    def start(self, *args):
        return subprocess.Popen([*base, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
                                start_new_session=True)

    def run(self, *args, expected=0):
        process = self.start(*args)
        out, log = process.communicate(timeout=60)
        events = [json.loads(line) for line in out.splitlines()]
        assert process.returncode == expected, (process.returncode, events, log)
        return events

    def check(self, text, expected=0):
        # Its own text keeps another session's result from answering the check.
        text += f"\n(* {self.dir.name} *)\n"
        script.write_text(text)
        command, plan_deps = self.descriptor()
        if self.saved is None:
            command += ["--plan-deps-key", plan_deps, "--write-cone-index"]
        else:
            command += ["--deps-output-key", self.saved, "--edit-base-sha", hashlib.sha256(self.checked.encode()).hexdigest()]
        events = self.run(*command, expected=expected)
        for event in events:
            if event["type"] == "cone_index":
                self.saved = event["deps_output_key"]
        self.checked = text
        verdict, = (event for event in events if event["type"] == "verdict")
        return verdict

    def prepare_command(self):
        return [*self.descriptor()[0], "--deps-output-key", self.saved, "--prepare"]

    def prepare(self):
        *states, last = self.run(*self.prepare_command())
        assert last["type"] == "preparation" and {event["type"] for event in states} <= {"prepared_state"}, (states, last)
        assert not any(Path(event["pending"]).exists() for event in states), states
        assert not list(self.states.rglob(".retain-*"))
        return [event["boundary"] for event in states], last["result"]


def prepare_proofs(session):
    # On a busy machine the theory's header is slow enough to get a state too.
    states, result = session.prepare()
    assert set(places) <= set(states) and result == "finished", (states, result)


def resumed_at(verdict):
    return verdict["timings"].get("resboundary", 0)


def answer(verdict):
    return {field: verdict[field] for field in ("ok", "failure", "detail", "probe_points")}


original = steps()
places = [end(original, name) for name in ("one", "two", "three", "four", "five", "six")]
edited = steps(five="ACCEPT_TAC TRUTH")
failing = steps(five="FAIL_TAC \"wrong\"")

# The next edit starts closer to its change and gets the same answer, passing or failing.
plain, prepared = Session("plain"), Session("prepared")
for session in (plain, prepared):
    session.check(original)
prepare_proofs(prepared)
assert prepared.prepare() == ([], "unused")
for text, code in ((edited, 0), (failing, 1)):
    without, with_states = plain.check(text, code), prepared.check(text, code)
    assert answer(with_states) == answer(without), (with_states, without)
    assert resumed_at(with_states) >= places[3] > resumed_at(without), (with_states, without)
    assert with_states["required_steps_ms"] < without["required_steps_ms"], (with_states, without)

# A preparation killed after its first state leaves that one. The check that
# resumes from it records what the next preparation needs to place the rest.
killed = Session("killed")
killed.check(original)
process = killed.start(*killed.prepare_command())
first = json.loads(process.stdout.readline())
while Path(first["pending"]).exists():
    pass
os.killpg(process.pid, signal.SIGKILL)
process.communicate(timeout=60)
assert first["boundary"] <= places[0], first
assert resumed_at(killed.check(edited)) == first["boundary"]
states, result = killed.prepare()
assert result == "finished" and states[-1] == end(edited, "six"), (states, result)
assert resumed_at(killed.check(failing, 1)) >= places[3]

# Killing only holbuild ends its HOL too, here in the middle of a long replay.
orphaned = Session("orphaned")
replaying = orphaned.dir / "replaying"
orphaned.check(original.replace("\nTheorem two:", f"""
val _ = (TextIO.closeOut (TextIO.openOut "{replaying}"); OS.Process.sleep (Time.fromSeconds 5));

Theorem two:"""))
replaying.unlink()
process = orphaned.start("--cooperate-dir", str(work / "cooperate"), "--child-charge", "256", *orphaned.prepare_command())
while not replaying.exists():
    assert process.poll() is None
process.kill()
process.wait(timeout=60)
killed_at = time.monotonic()
process.communicate(timeout=60)
assert time.monotonic() - killed_at < 3

# Checks without proof steps resume from saved declarations too.
stepless = Session("stepless", "--skip-proof-steps")
stepless.check(original)
prepare_proofs(stepless)
assert resumed_at(stepless.check(edited)) >= places[3]

# States made with a scratch file can't join the record of a check without one.
unsaved = Session("unsaved")
unsaved.check(original)
unsaved.flags = ("--no-checkpoint-saves",)
unsaved.run(*unsaved.prepare_command(), "--scratch-input", str(unsaved.dir / "descriptor"), expected=4)

# A check that probes may follow leaves a dependency heap to start from.
marked = Session("marked", "--probes-may-follow")
marked.check(original)
assert marked.prepare()[1] == "finished"

# The script changed after its last check.
script.write_text(edited)
assert prepared.prepare() == ([], "stale")

prepared.run(*prepared.prepare_command(), "--edit-base-sha", "0" * 64, expected=4)
