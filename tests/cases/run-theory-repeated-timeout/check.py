import os
import sys
from pathlib import Path

from theory_session import Project, Session

project = Project(os.environ.get("REAL_HOLBUILD_BIN", sys.argv[1]), Path(sys.argv[2]), sys.argv[3], "Slow")
LIMIT, LARGER_LIMIT = ("--tactic-timeout", "1"), ("--tactic-timeout", "10")
session = Session(project, "session", *LIMIT)


def script(proof, after=""):
    return f"""Theory Slow
Ancestors bool

fun slow g = (OS.Process.sleep (Time.fromReal 2.5); ALL_TAC g);
fun slow_accept g = (OS.Process.sleep (Time.fromReal 2.5); ACCEPT_TAC TRUTH g);

Theorem stuck: T /\\ T
Proof
  conj_tac >- ACCEPT_TAC TRUTH >> {proof}
QED
{after}"""


def check(text, *, failure="tactic_timeout"):
    """Whether the check resumed at the step that failed last."""
    verdict = session.check(text, expected=1 if failure else 0)
    assert verdict.get("failure") == failure, verdict
    return verdict["resume_kind"] == "failed_prefix"


STUCK, EDITED = "slow >> ACCEPT_TAC TRUTH", "slow >> ALL_TAC >> ACCEPT_TAC TRUTH"
check(script("ACCEPT_TAC TRUTH"), failure=None)
check(script(STUCK))
assert not check(script(STUCK)), "resumed the same proof into its timeout"
assert not check(script(STUCK)), "resumed the same proof into its timeout after a fresh run"
assert not check(script(STUCK, "\nTheorem later: T\nProof\n  ACCEPT_TAC TRUTH\nQED\n")), "an edit after the proof counted"

assert check(script(EDITED)), "an edited proof didn't resume"
assert not check(script(EDITED)), "resumed the edited proof into its own timeout"

FAILING, SLOW = 'FAIL_TAC "no"', "slow_accept"
check(script(FAILING), failure="proof")
assert check(script(SLOW)), "the failing step's edit didn't resume"
assert not check(script(SLOW)), "resumed a step that timed out where another tactic had failed"

session.flags = LARGER_LIMIT
assert check(script(SLOW), failure=None), "a larger limit didn't resume"
