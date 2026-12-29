#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

# run-theory --session-checkpoints DIR --failed-prefix-only resumes from DIR's
# states. A pass leaves DIR as it was, and a failed proof saves its prefix.

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
link_hol_toolchain_cache "$tmp/cache"
write_simple_project "$tmp/project" failed-prefix-only
write_action_theorem "$tmp/project" Parent "bool" parent_true "ACCEPT_TAC TRUTH"
write_action_theorem "$tmp/project" Target "Parent" placeholder "ACCEPT_TAC TRUTH"
write_simple_project "$tmp/library" library
write_action_theorem "$tmp/library" Library "bool" library_true "FAIL_TAC \"no\""
library_rev=$(init_git_repo "$tmp/library")
cat >> "$tmp/project/holproject.toml" <<TOML

[dependencies.library]
git = "$tmp/library"
rev = "$library_rev"
TOML
(cd "$tmp/project" && "$HOLBUILD_BIN" --cache-dir "$tmp/cache" build --tactic-timeout 1 ParentTheory) > "$tmp/parent.log" 2>&1 ||
  { cat "$tmp/parent.log" >&2; exit 1; }
holdir=$(cd "$tmp/project" && "$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)

python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import hashlib
import itertools
import json
import os
from machine_plan import load_plan
from pathlib import Path
import shutil
import subprocess
import sys

binary, work, holdir = sys.argv[1:]
work = Path(work)
project = work / "project"
source = project / "src/TargetScript.sml"
base = [binary, "--cache-dir", str(work / "cache")]
descriptor_file = work / "descriptor"
cones = work / "cones"
plan_deps = work / "plan-deps"
load_index = work / "load-index"
salts = itertools.count()


def script(proof, tail=""):
    """TargetScript.sml with PROOF as the second theorem's last step; each call's bytes differ after it."""
    return f"""Theory Target
Ancestors Parent
Libs bossLib

fun slow g = (OS.Process.sleep (Time.fromReal 30.0); ACCEPT_TAC TRUTH g);

Theorem first: T
Proof
  ACCEPT_TAC parent_true
QED

Theorem second: T /\\ T
Proof
  conj_tac >- ACCEPT_TAC TRUTH >> {proof}
QED

{tail}
(* {next(salts)} *)
"""


FAILS, PASSES, HANGS = "FAIL_TAC \"no\"", "ACCEPT_TAC TRUTH", "slow"


def holbuild(*args, expected, stdin=None):
    run = subprocess.run([*base, *args], cwd=project, text=True, capture_output=True, timeout=120, stdin=stdin)
    assert run.returncode == expected, (args, run.returncode, run.stdout, run.stderr)
    return run.stdout


def planned():
    plan = load_plan(holbuild("plan", "--json", "--tactic-timeout", "1", "--load-index-out", str(load_index),
                              "--plan-deps-out", str(plan_deps), "TargetTheory", expected=0))
    node, = [node for node in plan["nodes"] if node["id"] == "TargetTheory"]
    assert node["target"], "the descriptor's policy makes the theory a target"
    return plan, node


def full(_plan, node):
    return ["--target", "TargetTheory", "--input-key", node["input_key"], "--tactic-timeout", "1"]


def full_with_descriptor(plan, node):
    descriptor_file.write_text(node["descriptor"])
    return [*full(plan, node), "--descriptor", str(descriptor_file)]


def cold(plan, node):
    descriptor_file.write_text(node["descriptor"])
    return ["--descriptor", str(descriptor_file), "--cone-index-dir", str(cones),
            "--plan-deps-key", plan["plan_deps_key"], "--plan-deps", str(plan_deps), "--load-index", str(load_index)]


def saved(plan, node):
    descriptor_file.write_text(node["descriptor"])
    return ["--descriptor", str(descriptor_file), "--cone-index", cone]


def run(mode, session, text, *flags, resume=None, expected=0, only=("--failed-prefix-only",),
        stdin=None):
    """The run's events, by type, and the digest of its script."""
    source.write_text(text)
    out = holbuild("run-theory", "--holdir", holdir, "--event-fd", "1", "--session-checkpoints", str(session),
                   *only, *mode(*planned()), *(("--edit-base-sha", resume) if resume else ()), *flags,
                   expected=expected, stdin=stdin)
    events = [json.loads(line) for line in out.splitlines()]
    kinds = [event["type"] for event in events]
    if "outline_ready" in kinds:
        assert kinds.count("outline_ready") == 1, events
        assert kinds.index("deps_loaded") < kinds.index("outline_ready") < kinds.index("verdict"), events
    if "failed_prefix_saved" in kinds:
        assert kinds.index("failed_prefix_saved") < kinds.index("failed"), events
    digest = hashlib.sha256(text.encode()).hexdigest()
    return {event["type"]: event for event in events}, digest


def states(session):
    """The digest of every state and index in SESSION, whose leases a run renews."""
    return {str(path.relative_to(session)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in session.rglob("*") if path.is_file() and path.suffix not in (".lock", ".lease")}


def resumed(events, kind):
    assert events["verdict"]["resume_kind"] == kind, events


def assert_saved(events, digest):
    assert events["failed_prefix_saved"]["source_sha256"] == digest, events


def assert_unchanged(session, before, events):
    assert "failed_prefix_saved" not in events, events
    after = states(session)
    assert after == before, {path for path, _ in before.items() ^ after.items()}


source.write_text(script(PASSES))
receipt = json.loads(next(line for line in holbuild(
    "run-theory", "--holdir", holdir, "--event-fd", "1", "--write-cone-index", str(cones), "--force=theory",
    *full(*planned()), expected=0).splitlines() if '"cone_index"' in line))
cone = receipt["path"]

for mode, follow in ((full, full_with_descriptor), (cold, saved)):
    session = work / f"session-{mode.__name__}"

    # A pass with nothing to resume from saves nothing.
    events, _ = run(mode, session, script(PASSES), "--force=theory")
    assert_unchanged(session, {}, events)

    # A failed proof saves its prefix, and nothing of the theorem before it, also
    # when the run published its outline ahead of the proofs.
    reader, writer = os.pipe()
    events, failed = run(mode, session, script(FAILS), "--control-fd", "0", expected=1, stdin=reader)
    os.close(reader)
    os.close(writer)
    assert ("outline_ready" in events) == (mode is full), events
    assert events["verdict"]["failure"] == "proof", events
    assert events["verdict"]["proof_failure"]["theorem"] == "second", events
    assert_saved(events, failed)

    # Later runs start there: one that passes, one that breaks off outside a
    # proof, and one that fails in the proof again after both.
    before = states(session)
    events, _ = run(follow, session, script(PASSES), resume=failed)
    resumed(events, "failed_prefix")
    assert_unchanged(session, before, events)
    events, _ = run(mode, session, script(PASSES, tail='val _ = raise Fail "outside";'), resume=failed, expected=1)
    resumed(events, "failed_prefix")
    assert_unchanged(session, before, events)
    events, again = run(follow, session, script(FAILS), resume=failed, expected=1)
    resumed(events, "failed_prefix")
    assert_saved(events, again)

    # A step that times out keeps its prefix too.
    events, slow = run(mode, session, script(HANGS), resume=again, expected=1)
    assert events["verdict"]["failure"] == "tactic_timeout", events
    resumed(events, "failed_prefix")
    assert_saved(events, slow)

    # The same proof doesn't start where it timed out, but a changed one still does.
    events, slow = run(mode, session, script(HANGS), resume=slow, expected=1)
    resumed(events, None)
    assert_saved(events, slow)
    events, _ = run(mode, session, script(PASSES), resume=slow)
    resumed(events, "failed_prefix")

# The states of a checkpointed run serve a run that saves only a failed prefix,
# and stay usable after it, whether it passed or failed.
session = work / "session-checked"
_, checked = run(full, session, script(PASSES), "--force=theory", only=())
before = states(session)
events, _ = run(full, session, script(PASSES), resume=checked)
resumed(events, "context")
assert_unchanged(session, before, events)
events, failed = run(full, session, script(PASSES, tail=f"Theorem third: T\nProof\n  {FAILS}\nQED"), resume=checked, expected=1)
resumed(events, "context")
assert_saved(events, failed)
events, _ = run(full, session, script("ALL_TAC >> ACCEPT_TAC TRUTH"), resume=failed)
resumed(events, "context")


def heaps():
    """The inode of each stored heap with a theory's dependencies loaded."""
    return {path: path.stat().st_ino for path in work.glob("cache/checkpoint-store/probe-deps-*/deps_loaded.save")}


# A forced run restores nothing. One that saves its states also stores a heap with the
# dependencies loaded, unless there is one.
for mode in (full, cold):
    for heap in heaps():
        shutil.rmtree(heap.parent)
    forced, other = (work / f"session-{name}-{mode.__name__}" for name in ("forced", "other"))
    run(mode, forced, script(PASSES), "--force=theory")
    assert not heaps(), heaps()
    events, _ = run(mode, forced, script(PASSES), "--force=theory", only=())
    resumed(events, None)
    before = heaps()
    assert len(before) == 1, before
    events, _ = run(mode, work / f"session-new-{mode.__name__}", script(FAILS), expected=1)
    resumed(events, "deps")
    events, saved_on_first = run(mode, other, script(PASSES), only=())
    resumed(events, "deps")
    assert heaps() == before, (before, heaps())

    events, saved_by_forced = run(mode, forced, script(PASSES), "--force=theory", only=())
    resumed(events, None)
    assert not {"rstdepskb", "resctxn"} & events["verdict"]["timings"].keys(), events
    assert heaps() == before, (before, heaps())
    for session, saved_text in ((other, saved_on_first), (forced, saved_by_forced)):
        events, _ = run(mode, session, script("ALL_TAC >> ACCEPT_TAC TRUTH"), resume=saved_text)
        resumed(events, "context")


def descriptor_of(theory, *flags):
    plan = load_plan(holbuild("plan", "--json", "--tactic-timeout", "1", *flags, theory, expected=0))
    node, = [node for node in plan["nodes"] if node["id"] == theory]
    descriptor_file.write_text(node["descriptor"])
    return ["--target", theory, "--input-key", node["input_key"], "--tactic-timeout", "1",
            "--descriptor", str(descriptor_file)]


# A dependency package's theory takes no checkpoints. It runs and saves nothing.
session = work / "session-library"
out = holbuild("run-theory", "--holdir", holdir, "--event-fd", "1", "--session-checkpoints", str(session),
               "--failed-prefix-only", *descriptor_of("LibraryTheory"), expected=1)
kinds = [json.loads(line)["type"] for line in out.splitlines()]
assert "failed" in kinds and "failed_prefix_saved" not in kinds, out
assert states(session) == {}, states(session)


def refused(*args):
    out = holbuild("run-theory", "--holdir", holdir, "--event-fd", "1", "--failed-prefix-only", *args, expected=4)
    assert "--failed-prefix-only" in json.loads(out.splitlines()[-1])["detail"], out


# A target saves its states, or is pipelined and saves only a failure.
for mode in (full, full_with_descriptor):
    for only in ((), ("--failed-prefix-only",)):
        source.write_text(script(PASSES))
        plan, node = planned()
        assert node["pipeline"], node
        given = mode(plan, node)
        if mode is full and not only:
            given.append("--checkpoint-target")
        reader, writer = os.pipe()
        out = holbuild("run-theory", "--holdir", holdir, "--event-fd", "1", "--control-fd", "0", *only, *given,
                       expected=0, stdin=reader)
        os.close(reader)
        os.close(writer)
        assert ("outline_ready" in [json.loads(line)["type"] for line in out.splitlines()]) == bool(only), out


# Without a directory, a failed proof's state stays in the project.
for _ in range(2):
    source.write_text(script(FAILS))
    out = holbuild("run-theory", "--holdir", holdir, "--event-fd", "1", "--failed-prefix-only",
                   *full(*planned()), expected=1)
resumed({event["type"]: event for event in map(json.loads, out.splitlines())}, "failed_prefix")


# A run asked to save something else, or nothing, is refused.
target = full(*planned())
directory = ["--session-checkpoints", str(session)]
for flags in (["--checkpoint-target"], ["--probes-may-follow"], ["--skip-checkpoints"], ["--no-checkpoint-saves"],
              ["--scan-failures", "5"]):
    refused(*target, *directory, *flags)
for flag in ("--probes-may-follow", "--no-checkpoint-saves"):
    refused(*descriptor_of("TargetTheory", flag), *directory)
PY
