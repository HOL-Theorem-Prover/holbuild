import os
import sys
from pathlib import Path

from machine_plan import load_plan, run_cli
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


# Without the list of those modules a plan leaves nothing out, and doesn't start HOL to find them.
def plan(cache):
    planned = load_plan(run_cli([project.binary, "--cache-dir", str(work / cache), "plan", "--json", "TargetTheory"], "."))
    node, = (node for node in planned["nodes"] if node["target"])
    loads, = (row.split("\x01")[1:] for row in node["descriptor"].splitlines() if row.startswith("L\x01"))
    return node, dict(zip(("preload", "action", "script"), (field.split("\x02") for field in loads)))


def lists():
    return list((work / "bare").glob("hol-toolchains/*/analysers/.base-loaded/*"))


project.script.write_text(script(PRINTS, "Libs wordsLib\n"))
known, known_loads = plan("cache")
unknown, unknown_loads = plan("bare")
assert not lists()
assert (known["input_key"], known["self_key"]) == (unknown["input_key"], unknown["self_key"])
assert known_loads["script"] == unknown_loads["script"] and "library goalStack" in known_loads["script"], known_loads
assert known["deps_key"] != unknown["deps_key"]
for field, lib in ("preload", "external_lib"), ("action", "library"):
    left_out = set(unknown_loads[field]) - set(known_loads[field])
    assert f"{lib} goalStack" in left_out, (known_loads, unknown_loads)
    assert any("wordsLib" in load for load in known_loads[field]), known_loads

run_cli([project.binary, "--cache-dir", str(work / "bare"), "buildhol"], ".")
assert lists(), "buildhol didn't write the list"
assert plan("bare")[0]["deps_key"] == known["deps_key"]
