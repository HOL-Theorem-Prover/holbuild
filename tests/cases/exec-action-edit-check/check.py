"""Drive an edit through the worker's lease bridge and check the cache reads."""

import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
from dataclasses import dataclass, replace
from hashlib import sha256
from pathlib import Path
from uuid import uuid4

from holbuild_checkout import (
    CheckoutRecord, EditCheckResult, ProofRun, deducted_proof_time_us, edit_check_request,
)

BINARY, TMP, REMOTE = sys.argv[1:]
BINARY = os.environ.get("REAL_HOLBUILD_BIN", BINARY)
ROOT = Path(TMP)
PROJECT = ROOT / "project"
SCRIPT = PROJECT / "src/BScript.sml"
CAS = ROOT / "remote" / "cas"
CONTROL = ROOT / "control"
READS = CONTROL / "no-cache-gets"
ORIGINAL = SCRIPT.read_bytes()
PASSED = ORIGINAL.replace(b'FAIL_TAC "original failure"', b"simp[]")
LEASE = uuid4()


@dataclass(frozen=True)
class Seed:
    action: str
    spec: str


def action_specs(*args):
    command = [BINARY, "--remote-cache", REMOTE, "action-spec", "--upload", *args]
    text = subprocess.run(command, cwd=PROJECT, capture_output=True, text=True, check=True).stdout
    return {fields[4]: Seed(fields[1], fields[3]) for line in text.splitlines()
            if (fields := line.split()) and fields[0] == "action"}


def command(cache, *args, expected=0):
    result = subprocess.run(
        [BINARY, "--remote-cache", REMOTE, *args],
        env={**os.environ, "HOLBUILD_CACHE": str(ROOT / cache), "HOLBUILD_PROBE_LEASE": str(LEASE)},
        capture_output=True, text=True, timeout=90,
    )
    assert result.returncode == expected, result.stdout + result.stderr
    return result.stdout


def build(seed, cache="worker", expected=0, options=()):
    return command(cache, "exec-action", seed.spec, "--checkout", CHECKOUT, "--cone-records", "--share-heaps",
            "--cache-limit-gb", "100", *options, expected=expected)


def edit(source, seed, cache="worker", previous=ORIGINAL, on_verdict=lambda _: None, record=None,
         from_shared_heap=False):
    record = RECORD if record is None else record
    identifier = uuid4()
    request = edit_check_request(
        record, checkout_root=PROJECT, action=seed.action, attempt=LEASE, invocation=str(identifier),
        source=source, prepare=True,
    )
    with tempfile.TemporaryDirectory(dir=ROOT, prefix="edit-") as directory, socket.socket(socket.AF_UNIX) as listener:
        work = Path(directory)
        (work / "request").write_bytes(request)
        (work / "spec").write_bytes((CAS / seed.spec).read_bytes())
        (work / "checkout").write_text(CHECKOUT)
        (work / "previous-source").write_text(sha256(previous).hexdigest())
        (work / "call-attempt").write_text(str(identifier))
        listener.settimeout(30)
        listener.bind(str(work / "bridge"))
        listener.listen(1)
        env = {**os.environ, "HOLBUILD_CACHE": str(ROOT / cache), "HOLBUILD_PROBE_LEASE": str(identifier),
               "HOLBUILD_COMMAND_RECORD": str(work / "command.json")}
        argv = [BINARY, "--remote-cache", REMOTE, "exec-call", seed.spec, str(LEASE), "--cache-limit-gb", "100"]
        with (work / "output").open("w+") as output, subprocess.Popen(
            ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "exec-call", *argv],
            cwd=work, env=env, stdout=output, stderr=output,
        ) as process:
            try:
                with listener.accept()[0] as connection, connection.makefile("rb") as frames:
                    connection.settimeout(30)
                    tag, size = frames.readline().split()
                    assert tag == b"edit-result", tag
                    result = json.loads(frames.read(int(size)))
                    on_verdict(result)
                    connection.sendall(b"A")
                    assert frames.readline() == b"status 9\n"
                    assert frames.read(9) == b"completed"
                    connection.sendall(b"A")
                assert process.wait(timeout=30) == 0
                if from_shared_heap:
                    output.seek(0)
                    assert any(
                        line.startswith("holbuild shared-heap lookup ") and line.rstrip().endswith("result=hit")
                        for line in output
                    ), "the worker did not restore the dependency heap from the shared store"
            except BaseException:
                process.kill()
                output.seek(0)
                print(output.read(), file=sys.stderr)
                raise
        assert json.loads((work / "command.json").read_text())["edit_check"] == result
    statistics = result["statistics"]
    assert set(statistics["phases_ms"]) == {
        "validate", "analyse", "select", "cone", "parents", "admit", "start_hol",
        "replay", "run", "answer",
    }
    assert statistics["executions"] == len(result["execution_rows"].splitlines())
    assert result["file"] == sha256(source).hexdigest() and result["record"] == record.identity
    assert result["prepare"] is True
    return result


CHECKOUT = sha256(os.fsencode(f"host={os.uname().nodename}\nroot={PROJECT.resolve()}\n")).hexdigest()
RECORD = CheckoutRecord(Path(), "unused", "editcheck:BTheory", SCRIPT, "unused", sha256(b"checkout record").hexdigest())
seeds = action_specs("--probes-may-follow", "BTheory")
a, b, c = (seeds[f"editcheck:{name}Theory"] for name in "ABC")


def cache_key(action):
    return sha256(f"holbuild-remote-ac-v1\n{action}\n".encode()).hexdigest()


ac, cc = cache_key(a.action), cache_key(c.action)


def parent_reads():
    return [key for key in READS.read_text().splitlines() if key in {ac, cc}]
parent = ROOT / "remote" / "ac" / ac
build(a)
build(c)
first_parent = parent.read_bytes()
parent.unlink()
build(a, "alternate")
replacement = parent.read_bytes()
assert replacement != first_parent
parent.write_bytes(first_parent)
build(b, expected=1)
READS.unlink(missing_ok=True)

# Watch the execution before acknowledging the result. No failed state for
# this source is visible to callers until the child receives that acknowledgment.
below = ORIGINAL + b"\n(* after the failure *)\n"
probes = ROOT / "worker" / "checkpoint-store"
prior_generations = set(probes.glob("probe-*/*.gen"))


def before_save(result):
    assert result["verdict"] == "failed" and "original failure" in result["detail"], result
    assert "failed tactic input goals: 1" in result["detail"], result
    assert set(probes.glob("probe-*/*.gen")) == prior_generations

failure = edit(below, b, on_verdict=before_save)
assert set(probes.glob("probe-*/*.gen")) - prior_generations
assert failure["statistics"]["executions"] == 1, failure
assert parent_reads() == [ac]
passed = edit(PASSED, Seed(failure["action"], b.spec), previous=below)
assert passed["verdict"] == "passed", passed
assert passed["statistics"]["executions"] == 1, passed
SCRIPT.write_bytes(PASSED)
assert action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"].action == passed["action"]

after = PASSED + b"\nval _ = ();\n"
result = edit(after, Seed(passed["action"], b.spec), previous=PASSED)
assert result["verdict"] == "passed", result
READS.unlink(missing_ok=True)
loads_c = after.replace(b"if false then", b"if true then")
def check_new_parent(result):
    assert result["verdict"] == "passed", result
    assert sorted(parent_reads()) == sorted([ac, cc])

edit(loads_c, Seed(result["action"], b.spec), previous=after, on_verdict=check_new_parent)
assert edit(PASSED.replace(b"Ancestors A", b"Ancestors bool"), b)["reason"] == "dependencies_changed"

# A cone-free worker cannot answer. A worker with the old cone and parent
# must consult the store before answering even while HOL has already run.
assert edit(PASSED, b, "fresh")["reason"] == "cone_missing"
# Another host may know the dependency cone without holding this checkout's states.
build(b, "peer", expected=1, options=("--checkout", "f" * 64))
for directory in ("checkpoints", "checkpoint-store"):
    path = ROOT / "peer" / directory
    if path.exists():
        shutil.rmtree(path)
off_host = edit(PASSED, b, "peer", from_shared_heap=True)
assert off_host["verdict"] == "passed" and off_host["statistics"]["executions"] == 3, off_host
assert edit(PASSED, b, record=replace(RECORD, theory="editcheck:CTheory"))["reason"] == "stale_seed"
assert edit(PASSED, b, previous=b"no such source")["reason"] == "source_unavailable"
# Keep the HOL runtime, but make its analyser unavailable in this worker's cache.
toolchains = ROOT / "fresh" / "hol-toolchains"
shared_toolchains = toolchains.resolve()
entry = Path(os.environ["HOLDIR"]).resolve().parent.name
toolchains.unlink()
(toolchains / entry).mkdir(parents=True)
for name in ("hol", "build.ok", "theory-toolchain", "hol-source.manifest.toml", "hol-source.members"):
    (toolchains / entry / name).symlink_to(shared_toolchains / entry / name)
assert edit(PASSED, b, "fresh")["reason"] == "analysis_failed"
check_only = action_specs("--probes-may-follow", "--check-only", "BTheory")["editcheck:BTheory"]
assert edit(PASSED, check_only)["reason"] == "ineligible_seed"
SCRIPT.write_bytes(ORIGINAL)
for source, cache in ((PASSED, "stale-pass"), (below, "stale-fail")):
    parent.write_bytes(first_parent)
    build(b, cache, expected=1)
    local_manifest = ROOT / cache / "actions" / a.action / "manifest"
    assert local_manifest.read_bytes() == first_parent.split(b"manifest-text-v1\n", 1)[1]
    parent.write_bytes(replacement)
    (CONTROL / f"ac-stale-{ac}").write_bytes(first_parent)
    READS.unlink(missing_ok=True)
    result = edit(source, b, cache)
    assert result["verdict"] == "declined" and result["reason"] == "parent_changed", result
    assert result["statistics"]["executions"] > 0, result
    decline = EditCheckResult(result["verdict"], result["file"], result["record"], result["execution_rows"])
    assert not decline.proof_executions(RECORD)
    assert parent_reads() == [ac]
    assert not local_manifest.exists()
    assert not list((ROOT / cache / "action-locks").glob("*/cone-*"))
    ordinary = ROOT / "ordinary.result"
    build(b, cache, expected=1, options=("--result", str(ordinary)))
    fields = dict(line.split("=", 1) for line in ordinary.read_text().splitlines() if "=" in line)
    log = (CAS / fields["log"].split()[0]).read_text()
    run = ProofRun.from_log(log, run_id=fields["proof-attempt"])
    assert run is not None and run.executions
    selected = run.executions + decline.proof_executions(RECORD)
    assert deducted_proof_time_us(selected, 0) == deducted_proof_time_us(run.executions, 0) > 0
    assert local_manifest.read_bytes() == replacement.split(b"manifest-text-v1\n", 1)[1]

output_header = b"""
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["replayed"];
val _ = TextIO.closeOut (TextIO.openOut "replayed");
"""
with_output = ORIGINAL.replace(b"Ancestors A\n", b"Ancestors A\n" + output_header)
SCRIPT.write_bytes(with_output)
output_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(output_seed, "stale-fail", expected=1)
output_result = edit(with_output.replace(b'FAIL_TAC "original failure"', b"simp[]"), output_seed,
                     "stale-fail", previous=with_output)
assert output_result["verdict"] == "passed", output_result
assert output_result["statistics"]["executions"] == 3, output_result

# Model a manifest replacement after the failed-step state was kept.
# The cone is stale and no HOL child should start on that state.
generation = ROOT / "stale-fail" / "action-locks" / "manifests.generation"
generation.write_text("new generation")
replaced_local = edit(with_output + b"\n", output_seed, "stale-fail", previous=with_output)
assert replaced_local["reason"] == "cone_changed", replaced_local
assert replaced_local["statistics"]["executions"] == 0, replaced_local

print("PASS edit checks resume, bind source and revalidate only the parents before each verdict")
