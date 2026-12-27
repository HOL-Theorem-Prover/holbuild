import json
import os
import signal
import sys
import time
from pathlib import Path

from theory_session import Project, Session, answer

work = Path(sys.argv[2])
project = Project(os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1]), work, sys.argv[3], "Steps")
script = project.script

# This session needs the exporter's parent report with no proof runtime loaded.
shadowed = Session(project, "shadowed", "--skip-proof-steps", "--skip-checkpoints")
shadowed_names = Path(__file__).with_name("shadowed-names.sml").read_text()
shadowed_export = Path(__file__).with_name("shadowed-export.sml").read_text()
assert shadowed.check(shadowed_export + "\n" + shadowed_names)["ok"]

HEADER = """Theory Steps
Ancestors arithmetic

fun pause () = OS.Process.sleep (Time.fromMilliseconds 150);
fun slow tac goal = (pause (); tac goal);
"""


def steps(**proofs):
    return HEADER + "".join(
        f"\nTheorem {name}: T\nProof\n  slow ({proofs.get(name, 'simp[]')})\nQED\n"
        for name in ("one", "two", "three", "four", "five", "six"))


def end(text, theorem):
    return text.index("QED", text.index(f"Theorem {theorem}:")) + len("QED")


class PreparedSession(Session):
    def __init__(self, name, *flags):
        super().__init__(project, name, *flags)

    def prepare_command(self):
        return [*self.saved_command(self.plan()[0]["descriptor"]), "--prepare"]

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


original = steps()
places = [end(original, name) for name in ("one", "two", "three", "four", "five", "six")]
edited = steps(five="ACCEPT_TAC TRUTH")
failing = steps(five="FAIL_TAC \"wrong\"")

# Preparation and the next check also restore the script's open structures.
def with_shadowed_names(text):
    return text.replace("\nTheorem two:", "\n" + shadowed_names + "\nTheorem two:")


shadowed_steps = with_shadowed_names(original)
shadowed_edit = with_shadowed_names(steps(five='let val () = map () "" in ACCEPT_TAC TRUTH end'))
for mode, flags in (("proofs", ()), ("declarations", ("--skip-proof-steps",))):
    shadowed_resume = PreparedSession(f"shadowed-{mode}", *flags)
    assert shadowed_resume.check(shadowed_steps)["ok"]
    states, result = shadowed_resume.prepare()
    assert result == "finished" and end(shadowed_steps, "four") in states, (states, result)
    assert resumed_at(shadowed_resume.check(shadowed_edit)) >= end(shadowed_steps, "four")

# Save a declaration after the open and before the first proof. Later
# preparation needs both the proof runtime and the termination diagnostics.
termination = """
Definition countdown_def:
  countdown n = if n = 0 then 0 else countdown (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp[]
End
"""


def before_first_proof(text):
    return text.replace("\nTheorem one:", "\n" + shadowed_names + "\nval _ = pause ();\n\nTheorem one:").replace(
        "\nTheorem five:", "\n" + termination + "\nTheorem five:")


before_proof = PreparedSession("shadowed-before-proof")
before_proof_source = before_first_proof(original)
assert before_proof.check(before_proof_source)["ok"]
states, result = before_proof.prepare()
assert before_proof_source.index("val _ = pause ();") + len("val _ = pause ();") in states, states
assert result == "finished", (states, result)
with_termination_edit = before_proof_source.replace("WF_REL_TAC `measure I` >> simp[]",
                                                    "WF_REL_TAC `measure I` >> (simp[])")
assert resumed_at(before_proof.check(with_termination_edit)) >= end(before_proof_source, "four")

# The next edit starts closer to its change and gets the same answer, passing or failing.
plain, prepared = PreparedSession("plain"), PreparedSession("prepared")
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
killed = PreparedSession("killed")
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
orphaned = PreparedSession("orphaned")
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
stepless = PreparedSession("stepless", "--skip-proof-steps")
stepless.check(original)
prepare_proofs(stepless)
assert resumed_at(stepless.check(edited)) >= places[3]

# States made with a scratch file can't join the record of a check without one.
unsaved = PreparedSession("unsaved")
unsaved.check(original)
unsaved.flags = ("--no-checkpoint-saves",)
unsaved.run(*unsaved.prepare_command(), "--scratch-input", str(unsaved.dir / "descriptor"), expected=4)

# A check that probes may follow leaves a dependency heap to start from.
marked = PreparedSession("marked", "--probes-may-follow")
marked.check(original)
assert marked.prepare()[1] == "finished"

# The script changed after its last check.
script.write_text(edited)
assert prepared.prepare() == ([], "stale")

prepared.run(*prepared.prepare_command(), "--edit-base-sha", "0" * 64, expected=4)
