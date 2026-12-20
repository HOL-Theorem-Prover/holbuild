"""Proof completion is usable only in the diagnostic continuation."""

import json
import os
import subprocess
import sys
from pathlib import Path

binary, cache = sys.argv[1:]
source = Path("src/AScript.sml")
header = """Theory A
Ancestors bool string
Libs markerLib

val fail_later = ref false;
"""
first = """Theorem first:
  T
Proof
  ACCEPT_TAC TRUTH
QED
"""
first_fails = first.replace(
    "  ACCEPT_TAC TRUTH",
    '\n    (* QED appears in a comment before the tactic. *)\n'
    '    FAIL_TAC "first failed"\n'
    "  (* Another comment after the tactic. *)",
)
first_sets_flag = first.replace("ACCEPT_TAC TRUTH", """
  (fn goal => (fail_later := true; ALL_TAC goal)) >> ACCEPT_TAC TRUTH""".strip())
later = """Theorem later:
  T
Proof
  (fn goal => (print "ran later\\n";
               if !fail_later then FAIL_TAC "later failed" goal else ALL_TAC goal)) >>
  ACCEPT_TAC TRUTH
QED
"""
last = """Theorem last:
  T
Proof
  (fn goal => (print "ran last\\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
"""
group = r"""Theorem grouped:
  T /\ T
Proof
  (fn goal => (print "ran group theorem\n"; ALL_TAC goal)) >>
  CONJ_TAC >- ACCEPT_TAC TRUTH >> suspend "tail"
QED
Resume grouped[tail]:
  (fn goal => (print "ran group resume\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
Finalise grouped
"""
repeated = r"""local
in
Triviality aux:
  T
Proof
  (fn goal => (print "ran first aux\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
end

local
in
Triviality aux:
  T
Proof
  (fn goal => (print "ran second aux\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
end
"""

records = Path(cache, "checkpoint-store", "completed-proofs.lease")


def marks():
    return {path: path.stat().st_mtime_ns for path in records.glob("*/*")}


def run(script, *, scan, fails=(), cache_dir=None, checkpoints=False):
    source.write_text(header + script)
    command = [binary, "--json"]
    if cache_dir is not None:
        command += ["--cache-dir", os.path.relpath(cache_dir)]
    command += ["build", "--force=theory"]
    if not checkpoints:
        command += ["--skip-checkpoints"]
    if scan:
        command += ["--scan-failures", "5", "--retain-debug-artifacts"]
    env = {**os.environ, "HOLBUILD_ECHO_CHILD_LOGS": "1", "HOLBUILD_PIPELINE": "off"}
    if checkpoints:
        env["HOLBUILD_CHECKPOINT_EVERY_CONTEXT"] = "1"
    result = subprocess.run(command + ["ATheory"], capture_output=True, text=True, env=env)
    assert (result.returncode != 0) == bool(fails), (result.stdout, result.stderr)
    events = list(map(json.loads, result.stdout.splitlines()))
    log = Path(".holbuild/logs/current/scan/ATheory/instrumented-failure.log")
    messages = "\n".join(event["message"] for event in events if event["event"] == "message")
    output = log.read_text() if scan and fails else messages
    if scan and fails and checkpoints:
        output += "\n" + messages
    reports = [event["theorem"] for event in events if event["event"] == "proof_failure"]
    assert reports == (list(fails) if scan else []), reports
    return output, [event["failure"] for event in events if event["event"] == "node_failed"]


run(first + later, scan=False)
assert not marks()
output, _ = run(first + later, scan=True, cache_dir=cache)
seed = marks()
assert len(seed) == 2, (seed, output)

other_cache = Path(cache).with_name("other-cache")
other_cache.mkdir()
for shared in ("checkpoint-store", "hol-toolchains", "toolchain-trust"):
    (other_cache / shared).symlink_to(Path(cache, shared))
output, _ = run(first_fails + later, scan=True, fails=("first",), cache_dir=other_cache)
assert "ran later" not in output and "holbuild scan skipped proof: later" in output, output
assert marks() == seed

changed_statement = first_fails.replace("  T\n", "  T /\\ T\n")
output, _ = run(changed_statement + later, scan=True, fails=("first",))
assert "ran later" in output and "holbuild scan skipped proof: later" not in output, output
assert len(set(marks()) - set(seed)) == 1, marks()

output, _ = run(first_sets_flag + later + last, scan=True, fails=("later",))
assert "ran later" in output and "ran last" in output, output
assert len(set(seed) - set(marks())) == 1, marks()

output, _ = run(first_fails + later + last, scan=True, fails=("first",))
assert "ran later" in output and "ran last" not in output, output

saved = marks()
for directory in records.iterdir():
    os.utime(directory, (0, 0))
output, with_record = run(first_fails + later, scan=False, fails=("first",))
assert "ran later" not in output and marks() == saved
subprocess.run([binary, "gc", "--cache-only", "--days", "1"], check=True)
assert not marks()
output, without_record = run(first_fails + later, scan=False, fails=("first",))
assert "ran later" not in output and not marks()
assert with_record == without_record, (with_record, without_record)

same_name = repeated.replace("Triviality aux:", "Triviality grouped:")
before, between = same_name.strip().split("\n\n")
interleaved = before + "\n" + group.replace("Resume grouped", between + "\nResume grouped", 1)
run(first + interleaved, scan=True)
changed_resume = interleaved.replace('print "ran group resume', 'print "ran group resume again')
output, _ = run(first_fails + changed_resume, scan=True, fails=("first",))
assert "ran first aux" not in output and "ran second aux" not in output, output
assert "ran group theorem" in output and "ran group resume again" in output, output
saved = marks()
output, _ = run(first_fails + changed_resume, scan=True, fails=("first",))
assert "ran group theorem" not in output and "ran group resume again" not in output, output
assert output.splitlines().count("holbuild scan skipped proof: grouped") == 3, output
assert "holbuild scan skipped proof: grouped[tail]" in output and marks() == saved, output
output, _ = run(first + changed_resume, scan=False)
assert "ran group theorem" in output and "ran group resume again" in output, output
assert marks() == saved

opener, resume = group.split("Resume grouped", 1)
resume = "Resume grouped" + resume
run(opener + first + resume, scan=True)
changed_opener = opener.replace('print "ran group theorem', 'print "ran edited group theorem')
output, _ = run(changed_opener + first_fails + resume, scan=True, fails=("first",))
assert "ran group resume" in output, output

outer = """Resume grouped[tail]:
  suspend "inner"
QED
"""
inner = r"""Resume grouped[inner]:
  (fn goal => (print "ran inner resume\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
Finalise grouped
"""
run(opener + outer + first + inner, scan=True)
output, _ = run(opener + outer + first_fails + inner, scan=True, fails=("first",))
assert "ran inner resume" not in output, output
assert "holbuild scan skipped proof: grouped[inner]" in output, output
changed_outer = outer.replace('  suspend "inner"', '  ALL_TAC >> suspend "inner"')
output, _ = run(opener + changed_outer + first_fails + inner, scan=True, fails=("first",))
assert "ran inner resume" in output, output

run(opener + first + outer + inner, scan=True)
output, _ = run(opener + first_fails + outer + inner, scan=True, fails=("first",))
assert "holbuild scan skipped proof: grouped[tail]" in output, output
assert "holbuild scan skipped proof: grouped[inner]" in output, output
assert "ran inner resume" not in output, output

run(opener + first + outer + inner, scan=True, checkpoints=True)
output, _ = run(opener + first_fails + outer + inner, scan=True, fails=("first",), checkpoints=True)
assert "from: theorem-context checkpoint after grouped" in output, output
assert "holbuild scan skipped proof: grouped[tail]" in output, output
assert "holbuild scan skipped proof: grouped[inner]" in output, output
assert "ran inner resume" not in output, output
output, _ = run(opener + first_fails + changed_outer + inner, scan=True, fails=("first",), checkpoints=True)
assert "from: failed-prefix checkpoint in first" in output, output
assert "ran inner resume" in output, output

ordinary_opener = "(* Ordinary checkpoint seed. *)\n" + opener
run(ordinary_opener + first + outer + inner, scan=True)
saved = marks()
output, _ = run(ordinary_opener + first + outer + inner, scan=False, checkpoints=True)
assert "ran group theorem" in output and marks() == saved, output
output, _ = run(ordinary_opener + first_fails + outer + inner, scan=True,
                fails=("first",), checkpoints=True)
assert "from: theorem-context checkpoint after grouped" in output, output
assert "holbuild scan skipped proof: grouped[tail]" in output, output
assert "holbuild scan skipped proof: grouped[inner]" in output, output
assert "ran inner resume" not in output, output

local_group = (
    group.replace("Theorem grouped:", "Triviality grouped:")
    .replace('"tail"', '"smlname_tail"')
    .replace("[tail]:", "[smlname_tail] (* smlname in a comment *):")
)
run(first + local_group, scan=True)
output, _ = run(first_fails + local_group, scan=True, fails=("first",))
assert "ran group theorem" not in output and "ran group resume" not in output, output
assert "holbuild scan skipped proof: grouped[smlname_tail]" in output, output

run(first + repeated, scan=True)
output, _ = run(first_fails + repeated, scan=True, fails=("first",))
assert "ran first aux" not in output and "ran second aux" not in output, output
assert output.count("holbuild scan skipped proof: aux") == 2, output

literal = """Definition scan_literal_def:
  scan_literal (s : string) = s
End
val _ = add_strliteral_form {inj = “scan_literal”, ldelim = "«"};
Theorem literal:
  «(*» = s ==> T
Proof
  DISCH_TAC >> ACCEPT_TAC TRUTH
QED
"""
run(literal + first + later, scan=True)
output, _ = run(literal.replace("«(*»", "«(* edited»") + first_fails + later,
                scan=True, fails=("first",))
assert "ran later" in output and "holbuild scan skipped proof: later" not in output, output

named_resume = r"""Theorem named:
  p ==> T
Proof
  DISCH_TAC >> suspend "tail"
QED
Resume named[tail,smlname=sub]:
  (fn goal => (print "ran named resume\n"; ALL_TAC goal)) >> ACCEPT_TAC TRUTH
QED
val _ =
  if null (Thm.hyp sub) andalso Term.aconv (Thm.concl sub) boolSyntax.T
  then print "saw checked resume theorem\n"
  else raise Fail "wrong Resume theorem";
Finalise named
"""
run(first + named_resume, scan=True)
output, _ = run(first_fails + named_resume, scan=True, fails=("first",))
assert "ran named resume" in output and "saw checked resume theorem" in output, output
