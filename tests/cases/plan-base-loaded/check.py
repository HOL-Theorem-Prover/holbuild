import json
import os
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan, run_cli, slice_for
from theory_session import Project, Session

work = Path(sys.argv[2])
project = Project(os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1]), work, sys.argv[3], "Target")


def script(proof, libs=""):
    return f"""Theory Target
Ancestors arithmetic
{libs}
Theorem first: T
Proof
  ACCEPT_TAC TRUTH
QED

Theorem second: T /\\ T
Proof
  conj_tac >- ACCEPT_TAC TRUTH >> {proof}
QED
"""


FAILS = 'FAIL_TAC "no"'
PRINTS = f'goalStack.print_tac "here" >> {FAILS}'

# A proof that starts, and stops, naming such a module resumes from the states saved before.
session = Session(project, "session")
assert session.check(script("ACCEPT_TAC TRUTH"))["ok"]
session.check(script(FAILS), expected=1)
for proof in (PRINTS, FAILS):
    verdict = session.check(script(proof), expected=1)
    assert verdict["resume_kind"] == "failed_prefix", (proof, verdict)


def holbuild(cache, *args, **options):
    return run_cli([project.binary, "--cache-dir", str(work / cache), *args], ".", **options)


def plan(cache):
    return load_plan(holbuild(cache, "plan", "--json", "TargetTheory"))


def target(planned):
    node, = (node for node in planned["nodes"] if node["target"])
    loads, = (row.split("\x01")[1:] for row in node["descriptor"].splitlines() if row.startswith("L\x01"))
    return node, dict(zip(("preload", "action", "script"), (field.split("\x02") for field in loads)))


def replan(cache, base):
    """The plan of an edit against BASE."""
    file = work / "slice.json"
    file.write_text(json.dumps(slice_for(base, [{"path": str(project.script), "kind": "modified"}])))
    return json.loads(holbuild(cache, "plan", "--json", "--base-slice", str(file), "TargetTheory"))


def run(cache, node):
    """A run that plans in full and takes NODE's descriptor."""
    file = work / "descriptor"
    file.write_text(node["descriptor"])
    holdir = work / cache / Path(project.holdir).relative_to(work / "cache")
    holbuild(cache, "run-theory", "--event-fd", "1", "--holdir", str(holdir), "--target", "TargetTheory",
             "--input-key", node["input_key"], "--descriptor", str(file))


def lists(cache):
    return list((work / cache).glob("hol-toolchains/*/analysers/.base-loaded/*"))


# Without the list of those modules a plan leaves nothing out, and doesn't start HOL to find them.
PRINTS_PASS = 'goalStack.print_tac "here" >> ACCEPT_TAC TRUTH'
project.script.write_text(script(PRINTS_PASS, "Libs wordsLib\n"))
(known, known_loads), (unknown, unknown_loads) = target(plan("cache")), target(plan("bare"))
assert not lists("bare")
assert (known["input_key"], known["self_key"]) == (unknown["input_key"], unknown["self_key"])
assert known_loads["script"] == unknown_loads["script"] and "library goalStack" in known_loads["script"], known_loads
assert known["deps_key"] != unknown["deps_key"]
for field, lib in ("preload", "external_lib"), ("action", "library"):
    left_out = set(unknown_loads[field]) - set(known_loads[field])
    assert f"{lib} goalStack" in left_out, (known_loads, unknown_loads)
    assert any("wordsLib" in load for load in known_loads[field]), known_loads

record = work / "record.json"
subprocess.run(["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "sh",
                project.binary, "--cache-dir", str(work / "bare"), "buildhol"],
               check=True, env=dict(os.environ, HOLBUILD_COMMAND_RECORD=str(record)))
assert lists("bare"), "buildhol didn't write the list"
assert json.loads(record.read_text())["local_hol_starts"] == 1, record.read_text()
assert target(plan("bare"))[0]["deps_key"] == known["deps_key"]

# A run takes a descriptor from a plan made without the list, or with one that its cache lacks.
project.script.write_text(script(PRINTS_PASS))
known, unknown = plan("bare"), plan("moved")
assert target(known)[0]["deps_key"] != target(unknown)[0]["deps_key"]
run("bare", target(unknown)[0])
assert not lists("moved")
run("moved", target(known)[0])

# An edit is planned in full when the plan it starts from was made without the list.
project.script.write_text(script("goalStack.print_tac \"there\" >> ACCEPT_TAC TRUTH"))
stale, edited = replan("bare", unknown), replan("bare", known)
assert (stale["type"], stale.get("reason")) == ("fallback", "toolchain_changed"), stale
assert edited["type"] == "delta", edited
assert [node["deps_key"] for node in edited["nodes"]] == [target(known)[0]["deps_key"]], edited
