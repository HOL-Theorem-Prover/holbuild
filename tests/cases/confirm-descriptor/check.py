import fcntl
import hashlib
import json
import os
import subprocess
import sys
from itertools import product
from pathlib import Path

from open_files import has_open
from theory_session import Project, Session, answer

work = Path(sys.argv[2])
project = Project(os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1]), work, sys.argv[3], "Steps")
script = project.script
parent = Path("src/BaseScript.sml")
BASE = "Theory Base\nAncestors bool\n\nTheorem base: T\nProof\n  simp[]\nQED\n"
ran = work / "ran"
HEADER = f"""Theory Steps
Ancestors Base

fun slow tac goal =
  (TextIO.closeOut (TextIO.openOut "{ran}"); OS.Process.sleep (Time.fromMilliseconds 100); tac goal);
"""


def steps(**proofs):
    return HEADER + "".join(
        f"\nTheorem {name}: T\nProof\n  slow ({proofs.get(name, 'simp[]')})\nQED\n" for name in ("one", "two", "three"))


original = steps()
edited = steps(two="ACCEPT_TAC TRUTH")
failing = steps(two='FAIL_TAC "wrong"')


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


class EarlyRun:
    """A run of TEXT started with the descriptor of the session's last check."""

    def __init__(self, session, text, *args):
        self.session = session
        self.confirm = session.dir / "confirm"
        self.confirm.unlink(missing_ok=True)
        ran.unlink(missing_ok=True)
        old = session.plan()[0]["descriptor"]
        script.write_text(text)
        control, self.control = os.pipe()
        self.process = session.start(*session.saved_command(old), *session.edit_flags(), "--confirm-descriptor",
                                     str(self.confirm), "--control-fd", str(control), *args, pass_fds=[control])
        os.close(control)

    def await_hol(self):
        while not list(Path(".holbuild").rglob("*holbuild-gate*.loaded")):
            assert self.process.poll() is None, self.process.communicate()
        assert not ran.exists()

    def send(self, **message):
        os.write(self.control, (json.dumps(message) + "\n").encode())

    def ready(self, descriptor, key=None):
        self.confirm.write_text(descriptor)
        self.send(type="descriptor_ready", key=key or digest(descriptor))

    def finish(self, expected=0):
        events = self.session.finish(self.process, expected)
        if self.control is not None:
            os.close(self.control)
        return events

    def hang_up(self):
        os.close(self.control)
        self.control = None


def named(events, kind):
    event, = (event for event in events if event["type"] == kind)
    return event


def outcome(verdict):
    """What a verdict says, but for the names that each run gives its own points."""
    points = [[field for field in point.split("\t") if not field.startswith(("gen=", "attempt="))]
              for point in verdict["probe_points"]]
    return {**answer(verdict), "probe_points": points, "resume_kind": verdict["resume_kind"],
            "resumed_at": verdict["timings"].get("resboundary")}


def stored(session):
    """What a run leaves for a later one, but for logs, locks and the planner's own files."""
    roots = [session.states, Path(".holbuild"), work / "cache/actions", work / "cache/blobs"]
    return {file: file.read_bytes() for root in roots for file in root.rglob("*")
            if file.is_file() and "logs" not in file.parts and file.suffix not in (".lock", ".lease", ".deps")}


def recorded(session, keys):
    """The runs that the session's records name, by their input keys."""
    records = [file.read_bytes() for file in session.states.rglob("*") if file.is_file()]
    return [any(key.encode() in record for record in records) for key in keys]


def unchanged(descriptor):
    return descriptor


def confirmed(session, text, expected=0, change=unchanged):
    run = EarlyRun(session, text)
    run.await_hol()
    node = session.plan()[0]
    run.ready(change(node["descriptor"]))
    events = run.finish(expected)
    session.checked = text
    return node, events


def ordinary(session, text, expected=0):
    script.write_text(text)
    node = session.plan()[0]
    events = session.run(*session.saved_command(node["descriptor"]), *session.edit_flags(), expected=expected)
    session.checked = text
    return node, events


# A confirmed run is an ordinary run of the new plan, passing or failing, with or without points for probes.
parent.write_text(BASE)
script.write_text(original)
subprocess.run(project.command("build", "BaseTheory"), check=True, capture_output=True)
for kind, flags in (("plain", ()), ("marked", ("--probes-may-follow",))):
    early, late = Session(project, f"{kind}-early", *flags), Session(project, f"{kind}-late", *flags)
    for session in (early, late):
        session.check(original)
    keys = []
    for text, code in ((failing, 1), (edited, 0), (original, 0)):
        node, with_wait = confirmed(early, text, code)
        same_node, without = ordinary(late, text, code)
        assert node["input_key"] == same_node["input_key"], (node, same_node)
        assert [event["type"] for event in with_wait] == [event["type"] for event in without], (with_wait, without)
        verdicts = named(with_wait, "verdict"), named(without, "verdict")
        assert outcome(verdicts[0]) == outcome(verdicts[1]), verdicts
        keys.append(node["input_key"])
        assert recorded(early, keys) == recorded(late, keys), (recorded(early, keys), recorded(late, keys))
        if code == 0:
            outputs = named(with_wait, "outputs"), named(without, "outputs")
            for field in ("input_key", "manifest_sha256", "cutoff"):
                assert outputs[0][field] == outputs[1][field], outputs

# A run whose plan isn't confirmed says only why, runs none of the script and leaves everything as it was.
session = Session(project, "refused")
session.check(original)


def edit_script():
    script.write_text(failing)


def change_parent():
    parent.write_text(BASE.replace("simp[]", "ACCEPT_TAC TRUTH"))


def field(line, index):
    def change(descriptor):
        lines = descriptor.split("\n")
        fields = lines[line].split("\x01")
        fields[index] = digest(fields[index])
        lines[line] = "\x01".join(fields)
        return "\n".join(lines)
    return change


toolchain, exact_toolchain, heap_runtime = (field(1, index) for index in (1, 2, 3))
dependency_timeouts = field(2, 5)
for before_plan, plan_flags, change, key in (
        (edit_script, (), unchanged, None),
        (None, ("--tactic-timeout", "7"), unchanged, None),
        (None, (), toolchain, None),
        (None, (), heap_runtime, None),
        (None, (), dependency_timeouts, None),
        (None, (), unchanged, "0" * 64),
        (change_parent, (), unchanged, None)):
    script.write_text(original)
    before = stored(session)
    run = EarlyRun(session, edited)
    run.await_hol()
    if before_plan:
        before_plan()
    descriptor = change(session.plan(*plan_flags)[0]["descriptor"])
    run.ready(descriptor, key)
    event, = run.finish(3)
    assert (event["type"], event["reason"]) == ("incremental_fallback", "plan_not_confirmed"), event
    assert not ran.exists() and stored(session) == before, event
parent.write_text(BASE)

# So does one that is cancelled, or whose caller goes away, while HOL waits.
def cancel(run):
    run.send(type="cancel")


for stop, why in ((cancel, "cancelled"), (EarlyRun.hang_up, "control fd closed")):
    script.write_text(original)
    before = stored(session)
    run = EarlyRun(session, edited)
    run.await_hol()
    stop(run)
    event, = run.finish(3)
    assert event == {"type": "abandoned", "why": why}, event
    assert not ran.exists() and stored(session) == before, event


# None of them waits for memory that HOL is still queued for.
def refuse(run):
    run.ready(session.plan()[0]["descriptor"], "0" * 64)


memory = work / "memory"
memory.mkdir()
lease = memory / "lease-held"
lease.write_text(str(1024 ** 3))
with lease.open() as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    for stop, reason in ((refuse, "plan_not_confirmed"), (cancel, "cancelled"),
                         (EarlyRun.hang_up, "control fd closed")):
        script.write_text(original)
        before = stored(session)
        budget = memory / "budget"
        budget.unlink(missing_ok=True)
        run = EarlyRun(session, edited, "--cooperate-dir", str(memory), "--machine-max-mem", "1024",
                       "--child-charge", "1024")
        while not budget.exists():
            assert run.process.poll() is None, run.process.communicate()
        stop(run)
        event, = run.finish(3)
        assert reason in (event.get("reason"), event.get("why")), event
        assert not ran.exists() and stored(session) == before, event

# An input replaced or deleted while a run waits for the theory's lock isn't used under its old digest.
changing_input = Path("src/holbuild-gate.release")
run_lock, = (lock.resolve() for lock in Path(".holbuild").rglob("StepsScript.sml*.run.lock"))
check, prepare = (edited, session.edit_flags()), (session.checked, ["--prepare"])
for (text, flags), change in product((check, prepare), (lambda: changing_input.write_text("replaced"),
                                                        changing_input.unlink)):
    script.write_text(text)
    command = [*session.saved_command(session.plan()[0]["descriptor"]), *flags]
    before = stored(session)
    ran.unlink(missing_ok=True)
    with run_lock.open("a+") as held:
        fcntl.lockf(held, fcntl.LOCK_EX)
        process = session.start(*command)
        while not has_open(process.pid, run_lock):
            assert process.poll() is None, process.communicate()
        change()
        fcntl.lockf(held, fcntl.LOCK_UN)
        *loading, event = session.finish(process, 3)
    assert {step["type"] for step in loading} <= {"deps_loaded"}, loading
    assert (event["type"], event["reason"]) == ("incremental_fallback", "invalid_descriptor"), event
    assert not ran.exists() and stored(session) == before, event
    changing_input.write_text("")

# An input where holbuild writes its own settings is refused, not overwritten once the plan is confirmed.
config = Path("holproject.toml")
declared = config.read_text()
settings = Path("src/.holbuild/probe-points")
settings.parent.mkdir()
settings.write_text("declared")
config.write_text(declared.replace('"src/holbuild-gate.release"', f'"src/holbuild-gate.release", "{settings}"'))
script.write_text(original)
session.run("run-theory", "--event-fd", "1", "--holdir", project.holdir, "--target", "StepsTheory", "--input-key",
            session.plan()[0]["input_key"], "--session-checkpoints", str(session.states))
before = stored(session)
run = EarlyRun(session, edited)
run.ready(session.plan()[0]["descriptor"])
event, = run.finish(3)
assert (event["type"], event["reason"]) == ("incremental_fallback", "invalid_descriptor"), event
assert not ran.exists() and stored(session) == before, event
config.write_text(declared)

# Killing only holbuild ends the waiting HOL too, which holds the other end of these pipes.
script.write_text(original)
run = EarlyRun(session, edited)
run.await_hol()
run.process.kill()
run.process.wait(timeout=30)
assert run.process.communicate(timeout=30)[0] == "" and not ran.exists()
run.hang_up()

# The next edit is checked as if none of these runs had been there. Another build of the HOL planned it.
script.write_text(original)
_, events = confirmed(session, edited, change=exact_toolchain)
assert named(events, "verdict")["ok"], events

# It needs a saved run that hears its caller, and one that ends with an answer.
script.write_text(original)
saved = [*session.saved_command(session.plan()[0]["descriptor"]), "--confirm-descriptor", str(session.dir / "confirm")]
for flags in ([], ["--control-fd", "0", "--prepare"], ["--control-fd", "0", "--failed-prefix-only"],
              ["--control-fd", "0", "--tool-cache-dir", str(work / "tools")],
              ["--control-fd", "0", "--late-parent", "BaseTheory"], ["--control-fd", "0", "--force=theory"],
              ["--control-fd", "0", "--scan-failures=1"]):
    session.run(*saved, *flags, expected=4)
