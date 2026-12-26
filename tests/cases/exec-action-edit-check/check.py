"""Drive an edit through the worker's lease bridge and check the cache reads."""

import fcntl
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, replace
from hashlib import sha256
from pathlib import Path
from time import monotonic, sleep, time_ns
from uuid import uuid4

from holbuild_checkout import (
    CheckoutRecord, EditCheckResult, ProofRun, checkout_identity, deducted_proof_time_us, edit_check_request,
)
from remote_exec.formats import parse_result

BINARY, TMP, REMOTE = sys.argv[1:]
BINARY = os.environ.get("REAL_HOLBUILD_BIN", BINARY)
ROOT = Path(TMP)
PROJECT = ROOT / "project"
SCRIPT = PROJECT / "src/BScript.sml"
CAS = ROOT / "remote" / "cas"
CONTROL = ROOT / "control"
WORKER_TMP = ROOT / "worker-tmp"
WORKER_TMP.mkdir()
READS = CONTROL / "no-cache-gets"
ORIGINAL = SCRIPT.read_bytes()
PASSED = ORIGINAL.replace(b'FAIL_TAC "original failure"', b"simp[]")
LEASE = uuid4()
TIMING_PREFIX = "holbuild-preparation-v1 "
EDIT_TIMING_PREFIX = "holbuild-edit-timing-v1 "


@dataclass(frozen=True)
class EditTiming:
    event: str
    attempt: str
    start_us: int
    end_us: int

    def contains(self, other: "EditTiming") -> bool:
        return self.start_us <= other.start_us <= other.end_us <= self.end_us


def check_edit_timings(lines: list[str], attempt: str, *, refused: bool, retried: bool,
                       release_verdict: str | None) -> None:
    timings = [EditTiming(**json.loads(line.removeprefix(EDIT_TIMING_PREFIX)))
               for line in lines if line.startswith(EDIT_TIMING_PREFIX)]
    assert all(row.attempt == attempt and row.start_us <= row.end_us for row in timings), timings
    transport = [row for row in timings if row.event in {"exec", "pull", "put"}]
    assert len(transport) >= 3 and transport[0].event == "exec" and transport[-1].event == "put", timings
    assert all(row.event == "pull" for row in transport[1:-1]), timings
    assert all(left.end_us <= right.start_us for left, right in zip(transport, transport[1:])), timings
    if refused:
        assert timings == transport, timings
        return
    if release_verdict is not None:
        probe_copy = {"probe_state_remote", "probe_state_manifest"}
        events = {row.event for row in timings}
        if release_verdict == "failed":
            persistence = ["edit_spec_local", "probes_ready", "checked_index", "edit_spec_remote"]
            assert probe_copy.isdisjoint(events), timings
        else:
            assert release_verdict == "passed", release_verdict
            persistence = ["checked_index", "probe_state_remote", "edit_spec_remote"]
            assert probe_copy <= events, timings
        required = ["verdict", *persistence, "edit_publication", "action_unlocked", "post_result_tail"]
        intervals = [next(row for row in timings if row.event == event) for event in required]
        assert all(left.end_us <= right.start_us for left, right in zip(intervals, intervals[1:])), timings
        _, = (row for row in timings if row.event == "edit_spec_remote")
        return
    hydrate, = (row for row in timings if row.event == "hydrate")
    staged, = (row for row in timings if row.event == "hydblobs" and hydrate.contains(row))
    source, = (row for row in timings if row.event == "hydsource" and staged.contains(row))
    manifests, = (row for row in timings if row.event == "hydlibmanifests" and hydrate.contains(row))
    assert source.end_us <= staged.end_us <= manifests.start_us, timings
    assert {"hydcheck", "hydsave"} <= {row.event for row in timings if hydrate.contains(row)}, timings
    install, = (row for row in timings if row.event == "hydinstall")
    assert hydrate.end_us <= install.start_us, timings
    cutoff, = (row for row in timings if row.event == "hydcutoff" and install.contains(row))
    assert any(row.event == "hydcutofffull" and cutoff.contains(row) for row in timings), timings
    retries = [row for row in timings if row.event == "hydretry"]
    if retried:
        retry, = retries
        assert retry.contains(install), timings
    else:
        assert not retries, timings


@dataclass(frozen=True)
class Seed:
    action: str
    spec: str


def action_specs(*args, bundle=False):
    command = [BINARY, "--remote-cache", REMOTE, "action-spec", "--upload", *args]
    env = {**os.environ, "HOLBUILD_TEST_DEPS_BUNDLE_BYTES": "0"} if bundle else None
    text = subprocess.run(command, cwd=PROJECT, env=env, capture_output=True, text=True, check=True).stdout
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


def wait_for_source_views(cache: str) -> None:
    store = ROOT / cache / "checkpoint-store"
    for view in store.glob("probe-source-*/source-view"):
        subprocess.run(["flock", "-x", "-w", "15", view, "true"], check=True)


def failure_ready_markers(cache: str) -> Iterator[Path]:
    worker = ROOT / cache
    marker = ".holbuild/stage/*/*/holbuild-edit-failure-ready"
    yield from (worker / "action").glob(marker)
    yield from (worker / "checkpoint-store").glob(f"probe-source-*/{marker}")


def read_edit_frames(listener, process, on_verdict, lose_worker, worker_failure, refuse_build,
                     on_registered, on_failure, on_point, on_prepare):
    with listener.accept()[0] as connection, connection.makefile("rb") as frames:
        connection.settimeout(30)

        def next_frame(ack=b"A"):
            connection.sendall(ack)
            tag, size = frames.readline().split()
            return tag, frames.read(int(size))

        assert frames.readline() == b"admit 0\n"
        tag, payload = next_frame()
        registered = None
        if tag == b"edit-build":
            registered = json.loads(payload)
            on_registered()
            tag, payload = next_frame(b"S" if refuse_build else b"A")
        while tag in (b"edit-failure", b"edit-point-ready"):
            if tag == b"edit-failure":
                assert on_failure is not None, payload
                on_failure(json.loads(payload))
            else:
                assert on_point is not None, "worker did not advertise edit-point-ready"
                on_point(json.loads(payload))
            tag, payload = next_frame()
        if worker_failure:
            assert tag == b"status" and payload == b"failed", (tag, payload)
            connection.sendall(b"A")
            return None, None, registered
        assert tag == b"edit-result", (tag, payload)
        result = json.loads(payload)
        on_verdict(result)
        if lose_worker:
            assert result["verdict"] == "passed" and registered is not None
            process.terminate()
            return result, None, registered

        tag, payload = next_frame()
        if tag == b"edit-probes-ready":
            assert result["verdict"] == "failed" and result["handles"]
            tag, payload = next_frame()
        if tag == b"prepare-edit":
            assert on_prepare is not None, payload
            on_prepare(json.loads(payload))
            tag, payload = next_frame()
        publication = None
        if result["verdict"] == "passed":
            assert tag == b"edit-publication", (tag, payload)
            publication = json.loads(payload)
            tag, payload = next_frame()
        assert tag == b"status" and payload == b"completed", (tag, payload)
        connection.sendall(b"A")
        return result, publication, registered


def edit(source, seed, cache="worker", previous=ORIGINAL, on_verdict=lambda _: None, record=None,
         from_shared_heap=False, worker_failure=None, lose_worker=False, refuse_build=False,
         check_failed_point_timing=False, goal_differences=False, on_registered=lambda: None, request_extra=b"",
         on_failure=None, on_point=None, on_prepare=None, prepare=True, *, check_hydrate_retry=False,
         check_release_order=False, claim_order=None, cache_limit_gb=100, cache_min_free_gb=0):
    record = RECORD if record is None else record
    identifier = uuid4()
    request = edit_check_request(
        record, checkout_root=PROJECT, action=seed.action, attempt=LEASE, invocation=str(identifier),
        source=source, prepare=prepare, goal_differences=goal_differences,
    )
    trace_timing = check_failed_point_timing or refuse_build or check_hydrate_retry or check_release_order
    with tempfile.TemporaryDirectory(dir=ROOT, prefix="edit-") as directory, socket.socket(socket.AF_UNIX) as listener:
        work = Path(directory)
        (work / "request").write_bytes(request + request_extra)
        (work / "spec").write_bytes((CAS / seed.spec).read_bytes())
        (work / "checkout").write_text(CHECKOUT)
        (work / "previous-source").write_text(sha256(previous).hexdigest())
        (work / "call-attempt").write_text(str(identifier))
        listener.settimeout(30)
        listener.bind(str(work / "bridge"))
        listener.listen(1)
        env = {**os.environ, "HOLBUILD_CACHE": str(ROOT / cache), "HOLBUILD_PROBE_LEASE": str(identifier),
               "HOLBUILD_COMMAND_RECORD": str(work / "command.json"), "TMPDIR": str(WORKER_TMP)}
        if on_prepare is not None:
            env["HOLBUILD_REMOTE_EDIT_PREPARATION"] = "1"
        if claim_order is not None:
            created, leased = claim_order
            env["HOLBUILD_REMOTE_EDIT_ORDER"] = f"{created} {leased}"
        if on_point is not None:
            env["HOLBUILD_EDIT_POINT_READY"] = "1"
        else:
            env.pop("HOLBUILD_EDIT_POINT_READY", None)
        if trace_timing:
            env["HOLBUILD_REMOTE_PREPARATION_TRACE"] = str(identifier)
            env["HOLBUILD_REMOTE_EDIT_EXEC_START_US"] = str(time_ns() // 1000)
        argv = [BINARY, "--remote-cache", REMOTE, "exec-call", seed.spec, str(LEASE), "--cache-limit-gb", str(cache_limit_gb),
                "--cache-min-free-gb", str(cache_min_free_gb)]
        with (work / "output").open("w+") as output, subprocess.Popen(
            ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "exec-call", *argv],
            cwd=work, env=env, stdout=output, stderr=output,
        ) as process:
            try:
                result, publication, registered = read_edit_frames(
                    listener, process, on_verdict, lose_worker, worker_failure, refuse_build, on_registered, on_failure,
                    on_point, on_prepare,
                )
                if lose_worker:
                    return result
                assert process.wait(timeout=30) == 0
                if worker_failure:
                    output.seek(0)
                    assert worker_failure in output.read()
                if from_shared_heap:
                    output.seek(0)
                    assert any(
                        line.startswith("holbuild shared-heap lookup ") and line.rstrip().endswith("result=hit")
                        for line in output
                    ), "the worker did not restore the dependency heap from the shared store"
                if check_failed_point_timing:
                    output.seek(0)
                    lines = output.readlines()
                    trace = [json.loads(line.removeprefix(TIMING_PREFIX)) for line in lines
                             if line.startswith(TIMING_PREFIX)]
                    checked, = (row for row in trace if row["event"] == "checked")
                    assert checked["declarations"] > 0 and not checked["prefix_complete"], trace
                if trace_timing:
                    output.seek(0)
                    check_edit_timings(
                        output.readlines(), str(identifier), refused=refuse_build, retried=check_hydrate_retry,
                        release_verdict=result["verdict"] if check_release_order else None,
                    )
            except BaseException:
                process.kill()
                output.seek(0)
                print(output.read(), file=sys.stderr)
                raise
        summary = json.loads((work / "command.json").read_text())
        if worker_failure:
            assert "edit_check" not in summary
            return None
        assert summary["edit_check"] == result
        if publication is not None:
            assert summary["edit_publication"] == publication
            assert publication["action"] == result["action"] == registered["input_key"]
            phases = {"export", "publish"}
            if publication["status"] == "ready":
                phases.add("passed_to_ready")
            assert set(publication["phases_ms"]) == phases
            result["publication"] = publication
        result["registered"] = registered
    statistics = result["statistics"]
    assert set(statistics["phases_ms"]) == {
        "validate", "analyse", "select", "cone", "parents", "parents_precheck", "parents_recheck",
        "source_publish", "source_wait",
        "hydrate", "restore", "resume_modules", "admit", "start_hol", "replay", "run", "print_goal", "answer",
    }
    assert statistics["executions"] == len(result["execution_rows"].splitlines())
    assert result["file"] == sha256(source).hexdigest() and result["record"] == record.identity
    assert result["prepare"] is prepare
    return result


CHECKOUT = checkout_identity(PROJECT)
RECORD = CheckoutRecord(Path(), "unused", "editcheck:BTheory", SCRIPT, "unused", sha256(b"checkout record").hexdigest())
seeds = action_specs("--probes-may-follow", "BTheory")
a, b, c = (seeds[f"editcheck:{name}Theory"] for name in "ABC")


def cache_key(action):
    return sha256(f"holbuild-remote-ac-v1\n{action}\n".encode()).hexdigest()


ac, cc = cache_key(a.action), cache_key(c.action)


def parent_reads():
    return [key for key in READS.read_text().splitlines() if key in {ac, cc}]


@contextmanager
def hold_edit_at_parent_get(source: bytes, seed: Seed, cache: str):
    held = CONTROL / "action-get-enable"
    released = CONTROL / "action-get-release"
    observed = CONTROL / "action-get-count"
    key = CONTROL / "action-get-key"
    key.write_text(ac)
    held.touch()
    try:
        with ThreadPoolExecutor(max_workers=1) as calls:
            pending = calls.submit(edit, source, seed, cache)
            try:
                deadline = monotonic() + 12
                while not observed.exists() and not pending.done() and monotonic() < deadline:
                    sleep(0.01)
                assert observed.exists(), "the parent revalidation did not reach the cache"
                yield pending
            finally:
                released.touch()
    finally:
        for path in (held, released, observed, key):
            path.unlink(missing_ok=True)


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

# A cut inside the dependency rows sends the edit back to the seed scan.
build(b, "damaged-index", expected=1)
damaged_store = ROOT / "damaged-index" / "checkpoint-store"
damaged_index, = damaged_store.glob("checked-index.lease/*/current")
prefix, marker, _ = damaged_index.read_bytes().partition(b"\nholdep-mention ")
assert marker and b"\nspec-deps=" in prefix, prefix
damaged_index.write_bytes(prefix + b"\n")
recovered_source = PASSED + b"\n(* recover a truncated index *)\n"
recovered = edit(recovered_source, b, "damaged-index")
assert recovered["verdict"] == "passed", recovered
assert f"source={sha256(recovered_source).hexdigest()}" in damaged_index.read_text().splitlines()


def replay_preparation(offer, cache, work_root=ROOT):
    with tempfile.TemporaryDirectory(dir=work_root, prefix="preparation-") as directory:
        work = Path(directory)
        (work / "request").write_text(offer["file"])
        (work / "checkout").write_text(CHECKOUT)
        (work / "spec").write_bytes((ROOT / cache / "blobs" / offer["spec"]).read_bytes())
        cooperate = work / "memory"
        cooperate.mkdir()
        result = subprocess.run(
            [BINARY, "--remote-cache", REMOTE, "--cooperate-dir", str(cooperate),
             "--machine-max-mem", "128", "--child-charge", "64",
             "exec-call", offer["spec"], offer["attempt"], "--prepare-edit", "64"],
            cwd=work, env={**os.environ, "HOLBUILD_CACHE": str(ROOT / cache),
                           "HOLBUILD_TOOL_CACHE_DIR": "inherited-tools", "HOLBUILD_SCRATCH_INPUT": "inherited-scratch",
                           "HOLBUILD_REMOTE_PREPARATION_TRACE": "prepare",
                           "TMPDIR": str(WORKER_TMP)}, capture_output=True, text=True, timeout=30,
        )
        def diagnostics():
            return result.stdout, result.stderr, {
                path.name: path.read_text() for pattern in ("preparation-hol.log", "declarations")
                for path in (ROOT / cache / "action").rglob(pattern)
            }

        assert result.returncode == 0, diagnostics()
        prefix = "holbuild-preparation-v1 "
        trace = [json.loads(line.removeprefix(prefix)) for line in result.stderr.splitlines() if line.startswith(prefix)]
        assert any(row["event"] == "reservation-grant" and row["lease"].startswith("lease-preparation")
                   for row in trace), trace
        evidence = (work / "preparation-results").read_text().splitlines()
        assert evidence[-1] == "finished", (evidence, diagnostics())
        index, = (ROOT / cache / "checkpoint-store" / "checked-index.lease").glob("*/current")
        for retained in evidence[:-1]:
            tag, _, _, boundary = retained.split()
            pending = (work / f"retain-{boundary}").readlink()
            assert tag == "retained" and pending.parent.parent == index.parent, evidence
            assert pending.parent.is_dir() and not pending.exists(), evidence
        return evidence


def script_reader() -> bytes:
    return b'''val captured_script = OS.FileSys.fullPath "BScript.sml";
fun expect_source marker goal =
  let
    val input = TextIO.openIn captured_script
    val source = TextIO.inputAll input
    val _ = TextIO.closeIn input
  in
    if String.isSubstring marker source then ACCEPT_TAC TRUTH goal
    else raise Fail "stale captured script"
  end;

'''


def exercise_preparation():
    slow = b'''val length = String.size;
val (prepared_tools, prepared_scratch, preparation_data) = let
  val input = TextIO.openIn "BScript.sml"
  val full = TextIO.inputAll input
  val _ = TextIO.closeIn input
  val scratch = valOf (OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT")
  val mode = Posix.FileSys.S.toWord (Posix.FileSys.ST.mode (Posix.FileSys.stat scratch))
in
  if String.isSubstring ("check " ^ "original source") full
  then OS.Process.sleep (Time.fromMilliseconds 160)
  else raise Fail "incomplete source";
  if SysWord.andb (mode, 0wx1ff) = 0wx124 then () else raise Fail "writable scratch input";
  (valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR"), scratch, Word8Array.array (128 * 1024 * 1024, 0w42))
end;

val _ =
  if OS.FileSys.isDir prepared_tools andalso OS.FileSys.access (prepared_scratch, [OS.FileSys.A_READ])
  then () else raise Fail "preparation saved a transient input path";

'''
    marker = b"\n(* check original source *)\n"
    previous = ORIGINAL.replace(b"Theorem first:", slow.replace(b"160", b"0") + b"Theorem first:") + marker
    checked = PASSED.replace(b"Theorem first:", slow + b"Theorem first:") + marker
    offers = []
    before = os.environ.pop("HOLBUILD_CHECKPOINT_EVERY_CONTEXT", None)
    try:
        ordinary = PASSED.replace(b"Theorem first:", script_reader() +
                                  b"val _ = OS.Process.sleep (Time.fromMilliseconds 160);\n\nTheorem first:")
        SCRIPT.write_bytes(ordinary)
        result = ROOT / "prepare-build.result"
        build_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
        build(build_seed, "prepare-build", options=("--result", str(result)))
        build_offer = json.loads(result.with_suffix(".result.prepare").read_text())
        assert build_offer["spec"] == build_seed.spec
        prepared = replay_preparation(build_offer, "prepare-build")
        retained_states = {row.split()[1] for row in prepared[:-1]}
        assert retained_states, prepared
        first_edit = ordinary.replace(b"ALL_TAC >> simp[]", b'ALL_TAC >> expect_source "revision one"')
        edit_offers = []
        first = edit(first_edit, build_seed, "prepare-build", previous=ordinary, on_prepare=edit_offers.append)
        assert first["verdict"] == "passed" and first.get("used_state") in retained_states, (first, prepared)
        index, = (ROOT / "prepare-build" / "checkpoint-store" / "checked-index.lease").glob("*/current")
        assert any(line.startswith("edit-source ") for line in index.read_text().splitlines())
        edit_offer, = edit_offers
        newer = replay_preparation(edit_offer, "prepare-build")
        second_edit = first_edit.replace(b"revision one", b"revision two")
        second = edit(second_edit, Seed(first["action"], build_seed.spec), "prepare-build",
                      previous=first_edit, prepare=False)
        assert second["verdict"] == "passed" and second.get("used_state") in {
            row.split()[1] for row in newer[:-1]
        }, (second, newer)

        SCRIPT.write_bytes(previous)
        scratch = ROOT / "prepare-scratch-input"
        scratch.write_text("preparation scratch input")
        seed = action_specs("--probes-may-follow", "--tool-cache", "prepare",
                            "--scratch-input", str(scratch), "BTheory")["editcheck:BTheory"]
        build(seed, "prepare", expected=1)
        build(seed, "prepare-cold", expected=1)
        created = time_ns() // 1000
        accepted = edit(checked, seed, "prepare", previous=previous, on_prepare=offers.append,
                        claim_order=(created, created))
        edit(checked, seed, "prepare-cold", previous=previous, on_prepare=offers.append, prepare=False)
        assert offers, accepted
        offer, = offers
        late_offers = []
        late = edit(checked + b"\n(* previous edit retried late *)\n", seed, "prepare", previous=previous,
                    on_prepare=late_offers.append, claim_order=(created - 1, time_ns() // 1000))
        assert late["verdict"] == "passed" and not late_offers, (late, late_offers)
        remote_exec = Path(os.environ["HOLBUILD_ROOT"]) / "remote-exec"
        subprocess.run(
            ["uv", "run", "--frozen", "--project", str(remote_exec),
             "python", str(Path(__file__).with_name("real_preparation.py")),
             BINARY, REMOTE, str(PROJECT), str(ROOT / "prepare"), CHECKOUT, json.dumps(offer)],
            env={**os.environ, "PYTHONPATH": str(remote_exec)}, check=True, timeout=90,
        )
        scratch_fs = Path("/dev/shm")
        if not (scratch_fs.is_dir() and os.access(scratch_fs, os.W_OK) and shutil.disk_usage(scratch_fs).free >= 256 << 20):
            scratch_fs = ROOT
        evidence = replay_preparation(offer, "prepare", scratch_fs)
        _, state, _, boundary = evidence[0].split()
        leaf, = (ROOT / "prepare" / "checkpoint-store").glob(f"*/{state}")
        leaf.unlink()
        evidence = replay_preparation(offer, "prepare")
        assert any(line.split()[-1] == boundary for line in evidence[:-1]), evidence
        retained = {line.split()[1] for line in evidence[:-1]}
        edited = checked.replace(b"Theorem first:\n  T", b"Theorem first:\n  F")
        spec = Seed(accepted["action"], seed.spec)
        resumed = edit(edited, spec, "prepare", previous=checked, prepare=False)
        from_dependencies = edit(edited, spec, "prepare-cold", previous=checked, prepare=False)
        assert resumed["used_state"] in retained, (resumed, evidence)
        assert resumed["verdict"] == from_dependencies["verdict"] == "failed", (resumed, from_dependencies)
        assert resumed["goal_log"] == from_dependencies["goal_log"]
        cold_replay = from_dependencies["statistics"]["phases_ms"]["replay"]
        prepared_replay = resumed["statistics"]["phases_ms"]["replay"]
        assert cold_replay >= 150 and cold_replay - prepared_replay >= 150, (cold_replay, prepared_replay)
        after = checked + b"\n(* retain the earlier state in a new source family *)\n"
        carried = edit(after, spec, "prepare", previous=edited, prepare=False)
        assert carried["verdict"] == "passed", carried
        used = edit(edited, Seed(carried["action"], seed.spec), "prepare", previous=after, prepare=False)
        assert used["used_state"] == resumed["used_state"], (resumed, used)

        # Fill the declaration evidence before the unchanged slow declaration runs.
        cap = b'''val _ = HolbuildProbePoints.declaration_row
  (fn () => [CharVector.tabulate (16 * 1024 * 1024, fn _ => #"x")]);
'''
        capped = checked.replace(slow, cap + slow)
        SCRIPT.write_bytes(capped)
        capped_seed = action_specs("--probes-may-follow", "--tool-cache", "prepare",
                                   "--scratch-input", str(scratch), "BTheory")["editcheck:BTheory"]
        capped_edit = capped.replace(b"Theorem first:\n  T", b"Theorem first:\n  F")
        result = edit(capped_edit, capped_seed, "prepare-cold", previous=capped, prepare=False)
        assert result["verdict"] == "failed" and "used_state" not in result, result
        capped_replay = result["statistics"]["phases_ms"]["replay"]
        assert capped_replay >= 150, result["statistics"]
        print(f"edit replay after declaration evidence cap: {capped_replay} ms")
    finally:
        SCRIPT.write_bytes(ORIGINAL)
        if before is not None:
            os.environ["HOLBUILD_CHECKPOINT_EVERY_CONTEXT"] = before


exercise_preparation()


def check_failed_resume_source() -> None:
    cache = "source-failed-step"
    checked = ORIGINAL.replace(b"Theorem first:", script_reader() + b"Theorem first:")
    SCRIPT.write_bytes(checked)
    try:
        seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
        build(seed, cache, expected=1)
        edited = checked.replace(b'FAIL_TAC "original failure"', b'expect_source "new suffix"')
        result = edit(edited, seed, cache, previous=checked, prepare=False)
        assert result["verdict"] == "passed" and "." in result["used_state"], result
        assert result["publication"]["status"] == "ready", result
    finally:
        SCRIPT.write_bytes(ORIGINAL)


def check_first_edit_source_heap(*, fails_before_point: bool) -> None:
    cache = "source-deps-failed" if fails_before_point else "source-deps"
    lib = "FailedSourceLib" if fails_before_point else "EditSourceLib"
    signature = SCRIPT.with_name(f"{lib}.sig")
    library = SCRIPT.with_name(f"{lib}.sml")
    signature.write_text(f"signature {lib} = sig val source : string end\n")
    library.write_text(f"""structure {lib} :> {lib} =
struct
  val source = OS.Path.concat (OS.FileSys.getDir (), "BScript.sml")
end
""")
    reader = script_reader().replace(b'OS.FileSys.fullPath "BScript.sml"', f"{lib}.source".encode())
    header = f"Ancestors A\nLibs {lib}\n".encode()
    checked = PASSED.replace(b"Ancestors A\n", header)
    checked = checked.replace(b"Theorem first:", reader + b"Theorem first:")
    checked = checked.replace(b"ALL_TAC >> simp[]", b'ALL_TAC >> expect_source "seed revision"')
    error = b'val _ = raise Fail "before any point";\n'
    seed_source = checked.replace(header, header + b"\n" + error) if fails_before_point else checked
    SCRIPT.write_bytes(seed_source)
    try:
        seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
        build_log = build(seed, cache, expected=int(fails_before_point))
        store = ROOT / cache / "checkpoint-store"
        edited = checked.replace(b"val captured_script", b"val _ = ();\nval captured_script")
        edited = edited.replace(b"seed revision", b"edited revision")
        for from_peer in (True,) if fails_before_point else (False, True):
            if from_peer:
                shutil.rmtree(store)
            result = edit(edited, seed, cache, previous=seed_source, prepare=False, from_shared_heap=from_peer)
            assert result["verdict"] == "passed" and "used_state" not in result, result
            index, = (store / "checked-index.lease").glob("*/current")
            heap, = store.glob("probe-source-deps-*/deps_loaded.save")
            assert f"preload_family={heap.parent.name}" in index.read_text().splitlines(), (from_peer, build_log, result)
        if fails_before_point:
            shutil.rmtree(store)
            SCRIPT.write_bytes(edited.replace(b"edited revision", b"next marked revision"))
            next_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
            receipt = ROOT / "source-deps-next-marked.result"
            next_log = build(next_seed, cache, options=("--result", str(receipt)))
            next_result = parse_result(receipt.read_text())
            assert next_result.timings is not None and next_result.timings.get("resdepsn") == 1, (next_result, next_log)
    finally:
        SCRIPT.write_bytes(ORIGINAL)
        signature.unlink()
        library.unlink()


check_failed_resume_source()
check_first_edit_source_heap(fails_before_point=False)
check_first_edit_source_heap(fails_before_point=True)


statement = ORIGINAL.replace(b"Theorem edited:\n  T", b"Theorem edited:\n  T /\\ (1:num)")
ill_typed = edit(statement, b)
assert ill_typed["verdict"] == "failed" and "Type error in function application" in ill_typed["detail"], ill_typed

# E installs D into this worker's resident objects. B's concatenated load
# name is outside its recorded dependency cone.
d = action_specs("--probes-may-follow", "DTheory")["editcheck:DTheory"]
e = action_specs("--probes-may-follow", "ETheory")["editcheck:ETheory"]
bundled_e = action_specs("--probes-may-follow", "ETheory", bundle=True)["editcheck:ETheory"]
assert bundled_e.action == e.action
assert b"\ndeps-bundle " in (CAS / bundled_e.spec).read_bytes()
build(d)
build(e)
cached_result = ROOT / "cached-marked.result"
build(bundled_e, options=("--result", str(cached_result)))
cached = dict(line.split("=", 1) for line in cached_result.read_text().splitlines() if "=" in line)
assert cached["status"] == "cached" and "conewrite:1" in cached["phase-ms"].split(","), cached
assert "log" not in cached, cached

assert (ROOT / "worker/action/.holbuild/obj/src/DTheory.ui").is_file()
outside = PASSED.replace(b'if false then load ("../../../obj/src/C"', b'if true then load ("../../../obj/src/D"')
unlisted_parent = edit(outside, b)
assert unlisted_parent["verdict"] == "declined" and unlisted_parent["reason"] == "parent_changed", unlisted_parent
assert unlisted_parent["statistics"]["executions"] > 0, unlisted_parent

build(b, expected=1)
# The producer's watcher can still hold a view after the build returns.
wait_for_source_views("worker")
READS.unlink(missing_ok=True)

# The verdict carries the ordinary handle while its state is still behind the ACK.
below = ORIGINAL + b"\n(* after the failure *)\n"
probes = ROOT / "worker" / "checkpoint-store"
prior_generations = set(probes.glob("probe-*/*.gen"))


def at_verdict(result):
    assert result["verdict"] == "failed" and "original failure" in result["detail"], result
    handle, = result["handles"]
    assert handle.startswith("holbuild probe-point\t") and "\tstate=saved\t" in handle
    assert set(probes.glob("probe-*/*.gen")) == prior_generations
    marker, = failure_ready_markers("worker")
    sleep(5.2)
    assert marker.is_file(), "HOL gave up waiting for the verdict acknowledgement"
    assert set(probes.glob("probe-*/*.gen")) == prior_generations


failure = edit(below, b, on_verdict=at_verdict, check_release_order=True)
assert set(probes.glob("probe-*/*.gen")) - prior_generations
assert failure["statistics"]["executions"] == 1, failure
assert parent_reads() == [ac]

def check_source_upload_overlaps_hol(cache: str, *, reject: bool) -> None:
    build(b, cache, expected=1)
    marker_text = f"source publication gate {cache}"
    source = ORIGINAL.replace(b"original failure", marker_text.encode())
    digest = sha256(source).hexdigest()
    key = CONTROL / "cas-put-key"
    held = CONTROL / "cas-put-enable"
    observed = CONTROL / "cas-put-count"
    released = CONTROL / "cas-put-release"
    refusal = CONTROL / f"cas-put-status-{digest}"
    key.write_text(digest)
    held.touch()
    if reject:
        refusal.write_text("403")

    def check_verdict(result) -> None:
        assert result["statistics"]["phases_ms"]["source_publish"] > 0, result
        if reject:
            assert result["verdict"] == "declined" and result["reason"] == "source_unavailable", result
            assert not (CAS / digest).exists()
        else:
            assert (CAS / digest).read_bytes() == source
            assert result["verdict"] == "failed" and marker_text in result["detail"], result

    try:
        with ThreadPoolExecutor(max_workers=1) as calls:
            pending = calls.submit(
                edit, source, b, cache, on_verdict=check_verdict,
                on_registered=(ROOT / cache / "blobs" / digest).unlink,
            )
            try:
                deadline = monotonic() + 12
                while not pending.done() and monotonic() < deadline:
                    if observed.exists() and any(failure_ready_markers(cache)):
                        break
                    sleep(0.01)
                else:
                    raise AssertionError("HOL did not reach its verdict with the source upload held")
                assert not (CAS / digest).exists()
                assert any(ROOT.glob("edit-*/holbuild-*/remote-cache-zstd-put-*"))
                assert not any(WORKER_TMP.iterdir())
            finally:
                released.touch()
            pending.result()
    finally:
        for path in (held, released, observed, key, refusal):
            path.unlink(missing_ok=True)


check_source_upload_overlaps_hol("source-gate", reject=False)
check_source_upload_overlaps_hol("source-refusal", reject=True)

build(d, "cone-race")
build(b, "cone-race", expected=1)
gc_cache = ROOT / "cone-race-gc"
gc_cache.mkdir()
for directory in ("actions", "action-locks"):
    (gc_cache / directory).symlink_to(ROOT / "cone-race" / directory)
for evicted, verdict in ((d, "failed"), (c, "declined")):
    with hold_edit_at_parent_get(below, b, "cone-race") as pending:
        manifest = ROOT / "cone-race" / "actions" / evicted.action / "manifest"
        os.utime(manifest, (1, 1))
        command(gc_cache.name, "cache", "gc", "--days", "365")
        assert not manifest.exists(), manifest
    result = pending.result()
    assert result["statistics"]["executions"] > 0, result
    assert result["verdict"] == verdict, result
    if verdict == "declined":
        assert result["reason"] == "cone_changed", result
    else:
        assert "original failure" in result["detail"], result

build(b, "above", expected=1)
above = ORIGINAL.replace(b"simp[]", b'FAIL_TAC "failure above the saved step"', 1)
SCRIPT.write_bytes(above)
above_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
ordinary_result = ROOT / "above-ordinary.result"
build(above_spec, "ordinary", expected=1, options=("--result", str(ordinary_result)))
log_sha = next(line.split()[0][4:] for line in ordinary_result.read_text().splitlines() if line.startswith("log="))
ordinary = (CAS / log_sha).read_text()
SCRIPT.write_bytes(ORIGINAL)
with ThreadPoolExecutor(max_workers=2) as calls:
    earlier_call = calls.submit(edit, above, b, "above")
    later_call = calls.submit(edit, below, b, "above")
    earlier = earlier_call.result()
    later = later_call.result()
assert earlier["verdict"] == "failed" and "failure above the saved step" in earlier["detail"], earlier
assert later["verdict"] == "failed" and "original failure" in later["detail"], later
assert earlier["statistics"]["executions"] == 1, earlier
header = b"holbuild goal state at failed fragment: "
top_end = "holbuild end failed tactic top input goal\n"
top_start = ordinary.index(header.decode())
assert earlier["goal_log"] == ordinary[top_start:ordinary.index(top_end, top_start) + len(top_end)]

# The all-goals budget lands inside the printer's UTF-8 code point at byte 4096.
multi = ORIGINAL.replace(
    b'Theorem first:\n  T\nProof\n  simp[]',
    rb'''val _ = Parse.temp_add_user_printer ("wide_goal", ``T``,
  fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
    smpp.add_string ("xx" ^ String.concat (List.tabulate (1500, fn _ => "\226\136\167"))));

Theorem first:
  T /\ T
Proof
  CONJ_TAC >> FAIL_TAC "two goals"''',
)
multi_base = multi.replace(b'CONJ_TAC >> FAIL_TAC "two goals"', b"simp[]")
SCRIPT.write_bytes(multi_base)
multi_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(multi_seed, "wide-goals", expected=1)

SCRIPT.write_bytes(multi)
multi_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
multi_result = ROOT / "multi-ordinary.result"
build(multi_spec, "ordinary", expected=1, options=("--result", str(multi_result)))
multi_log_sha = next(
    line.split()[0][4:] for line in multi_result.read_text().splitlines() if line.startswith("log=")
)
ordinary_multi = (CAS / multi_log_sha).read_bytes()
end = b"holbuild end all failed tactic input goals\n"
start_at = ordinary_multi.index(header)
end_at = ordinary_multi.index(end, start_at) + len(end)
SCRIPT.write_bytes(multi_base)
diff_seed = action_specs("--probes-may-follow", "--goal-differences", "BTheory")["editcheck:BTheory"]
full_failure = edit(multi, diff_seed, "wide-goals", previous=multi_base)
assert full_failure["registered"] == {"input_key": multi_spec.action, "spec_sha256": multi_spec.spec}
SCRIPT.write_bytes(ORIGINAL)
assert full_failure["verdict"] == "failed", full_failure
assert len(full_failure["detail"]) <= 500 and "\n" not in full_failure["detail"]
assert "truncated after 4095 bytes" in full_failure["goal_log"]
assert len(full_failure["goal_log"].encode()) > 500
assert full_failure["goal_log"].encode() == ordinary_multi[start_at:end_at]
assert full_failure["handles"]

diff_source = multi.replace(
    rb"T /\ T" + b"\nProof\n  CONJ_TAC",
    rb"T ==> ((0:num) = 0 /\ (1:num) = 1)" + b"\nProof\n  disch_tac >> CONJ_TAC",
)

def diff_at_verdict(result):
    assert result["verdict"] == "failed" and "two goals" in result["detail"], result
    marker, = failure_ready_markers("wide-goals")
    log, = (text for path in marker.parent.glob("*.log") if header in (text := path.read_bytes()))
    count = log.index(b"holbuild failed tactic input goal count: ", log.index(header))
    goals = log.index(b"holbuild failed tactic top input goal:\n", count)
    report = log[log.index(header):log.index(b"\n", count) + 1] + log[goals:log.index(end) + len(end)]
    assert result["goal_log"].encode() == report
    assert b"holbuild goal 2 of 2:\nFirst 1 assumptions as in goal 1:\n" in report
    assert b"1 = 1" in report and b"truncated" not in report

SCRIPT.write_bytes(diff_source)
diff_spec = action_specs("--probes-may-follow", "--goal-differences", "BTheory")["editcheck:BTheory"]
SCRIPT.write_bytes(multi_base)
diff_failure = edit(diff_source, multi_seed, "wide-goals", previous=multi_base,
                    goal_differences=True, on_verdict=diff_at_verdict)
assert diff_failure["registered"] == {"input_key": diff_spec.action, "spec_sha256": diff_spec.spec}
SCRIPT.write_bytes(ORIGINAL)


# A mutation inside the failing tactic rules out saving its proof state.
mutated = ORIGINAL.replace(
    b'FAIL_TAC "original failure"',
    b'(fn goal => (Theory.new_type ("edit_state", 0); FAIL_TAC "failure after theory mutation" goal))',
)
mutation = edit(mutated, b, "above")
assert mutation["verdict"] == "failed" and "failure after theory mutation" in mutation["detail"], mutation

# With a separate blob mount, losing a symbolic link's target is a worker
# failure even when HOL has already reported a failed proof.
shared_memory = Path("/dev/shm")
if shared_memory.is_dir() and os.access(shared_memory, os.W_OK) and shared_memory.stat().st_dev != ROOT.stat().st_dev:
    scratch = ROOT / "scratch.txt"
    scratch.write_text("edit-check scratch input\n")
    scratch_proof = ORIGINAL.replace(
        b'FAIL_TAC "original failure"',
        b'''(fn goal =>
          (if false then
             OS.FileSys.remove (Posix.FileSys.readlink (valOf (OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT")))
           else ();
           FAIL_TAC "original failure" goal))''',
    )
    SCRIPT.write_bytes(scratch_proof)
    scratch_seed = action_specs("--probes-may-follow", "--scratch-input", str(scratch), "BTheory")["editcheck:BTheory"]
    SCRIPT.write_bytes(ORIGINAL)
    with tempfile.TemporaryDirectory(dir=shared_memory, prefix="holbuild-edit-") as blob_mount:
        scratch_cache = ROOT / "evicted"
        scratch_cache.mkdir()
        (scratch_cache / "blobs").symlink_to(blob_mount)
        (scratch_cache / "hol-toolchains").symlink_to((ROOT / "worker" / "hol-toolchains").resolve())
        build(scratch_seed, "evicted", expected=1)
        edit(scratch_proof.replace(b"if false then\n", b"if true then\n"), scratch_seed, "evicted",
             previous=scratch_proof, worker_failure="a scratch input left the worker's cache")
        scratch_reports = []
        edit(scratch_proof.replace(b"if false then\n", b"if true then\n"), scratch_seed, "evicted",
             previous=scratch_proof, worker_failure="a scratch input left the worker's cache",
             request_extra=b"scan_failures=5\n", on_failure=scratch_reports.append)
        assert [report["theorem"] for report in scratch_reports] == ["edited"], scratch_reports

SCRIPT.write_bytes(PASSED)
passing_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
busy_source = PASSED + b"\n(* publication lease refused *)\n"
busy_key = CONTROL / "cas-put-key"
busy_gate = CONTROL / "cas-put-enable"
busy_seen = CONTROL / "cas-put-count"
busy_key.write_text(sha256(busy_source).hexdigest())
busy_gate.touch()


def await_busy_put():
    deadline = monotonic() + 12
    while monotonic() < deadline:
        if busy_seen.exists() and busy_seen.read_text() == "1":
            return
        sleep(0.01)
    raise AssertionError("the edited-source PUT did not reach the store before the build refusal")


try:
    busy = edit(busy_source, Seed(failure["action"], b.spec), previous=below,
                refuse_build=True, on_registered=await_busy_put)
finally:
    (CONTROL / "cas-put-release").touch()
    for path in (busy_key, busy_gate, busy_seen):
        path.unlink(missing_ok=True)
assert busy["verdict"] == "declined" and busy["reason"] == "build_in_flight", busy
assert busy["action"] != passing_spec.action, busy
assert not (ROOT / "remote" / "ac" / cache_key(busy["action"])).exists()


def seed_conflicting_manifest(cache, action):
    manifest = first_parent.split(b"manifest-text-v1\n", 1)[1].replace(
        f"input_key={a.action}".encode(), f"input_key={action}".encode(),
    )
    entry = ROOT / cache / "actions" / action / "manifest"
    entry.parent.mkdir(parents=True, exist_ok=True)
    entry.write_bytes(manifest)
    return entry



# An old local entry under this key must not stand in for this edit's output.
local_entry = seed_conflicting_manifest("worker", passing_spec.action)
previous_manifest = local_entry.read_bytes()
passed = edit(PASSED, Seed(failure["action"], b.spec), previous=below, check_failed_point_timing=True)
assert passed["verdict"] == "passed", passed
assert passed["statistics"]["executions"] == 1, passed
assert [len(part) for part in passed["used_state"].split(".")] == [64, 64], passed
assert passed["registered"] == {"input_key": passing_spec.action, "spec_sha256": passing_spec.spec}
assert passed["publication"]["status"] == "ready", passed
passing_entry = ROOT / "remote" / "ac" / cache_key(passing_spec.action)
assert passing_entry.is_file()
assert local_entry.read_bytes() != previous_manifest
passing_entry.unlink()
ordinary_result = ROOT / "passing-ordinary.result"
build(passing_spec, "ordinary", options=("--result", str(ordinary_result)))
ordinary = dict(line.split("=", 1) for line in ordinary_result.read_text().splitlines()[1:])
assert json.loads(ordinary["outputs"]) == passed["publication"]["outputs"]
assert ordinary["toolchain-exact"] == passed["publication"]["toolchain_exact"]
assert passing_entry.is_file()

# Lose an unused dependency's signature after the proof passes. Publication
# needs to install C, while the checked context must survive the refusal.
c_manifest = (ROOT / "remote" / "ac" / cc).read_text()
c_sig = next(line.split()[2] for line in c_manifest.splitlines() if line.startswith("blob sig "))
unavailable = CONTROL / f"cas-get-status-{c_sig}"
worker_cache = ROOT / "ordinary"
c_sig_paths = [
    worker_cache / "blobs" / c_sig,
    worker_cache / "action/.holbuild/obj/src/CTheory.sig",
    worker_cache / "action/.holbuild/obj/src/.hol/objs/CTheory.sig",
]


def fail_late_hydrate(result):
    assert result["verdict"] == "passed", result
    for path in c_sig_paths:
        path.unlink(missing_ok=True)
    unavailable.write_text("404")


new_theorem = b"\nTheorem after_storage:\n  T\nProof\n  simp[]\nQED\n"
# A change before the first context and an evicted preload require a remote heap restore.
store = worker_cache / "checkpoint-store"
index, = store.glob("checked-index.lease/*/current")
preload = next(row.removeprefix("preload_family=") for row in index.read_text().splitlines()
               if row.startswith("preload_family="))
(store / preload / "deps_loaded.save").unlink()
unstored_source = PASSED.replace(b"Theorem first:", b"val _ = ();\n\nTheorem first:") + new_theorem
try:
    unstored = edit(unstored_source, passing_spec, "ordinary", previous=PASSED,
                    on_verdict=fail_late_hydrate, from_shared_heap=True)
finally:
    unavailable.unlink(missing_ok=True)
assert unstored["verdict"] == "passed" and unstored["publication"]["status"] == "not_stored", unstored
assert unstored["publication"]["error"], unstored
assert not (ROOT / "remote" / "ac" / cache_key(unstored["action"])).exists()
rows = index.read_text().splitlines()
assert f"source={sha256(unstored_source).hexdigest()}" in rows, rows
family = next(row.removeprefix("family=") for row in rows if row.startswith("family="))
contexts = [row.split() for row in rows if row.startswith("context-ref ")]
assert any(int(fields[2]) >= len(PASSED) and (store / family / fields[5]).is_file() for fields in contexts), rows

lost_source = PASSED + b"\n(* worker lost before export *)\n"
lost = edit(lost_source, Seed(passed["action"], b.spec), previous=PASSED, lose_worker=True)
lost_entry = ROOT / "remote" / "ac" / cache_key(lost["action"])
assert not lost_entry.exists()
SCRIPT.write_bytes(lost_source)
lost_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
assert lost_spec.action == lost["action"]
build(lost_spec, "ordinary")
assert lost_entry.is_file()

# The exporter runs in the script's namespace, where rows is a constructor.
after = PASSED + b"\ndatatype layout = rows | columns;\n"
result = edit(after, Seed(passed["action"], b.spec), previous=PASSED)
assert result["verdict"] == "passed", result
READS.unlink(missing_ok=True)
loads_c = after.replace(b"if false then", b"if true then")
def check_new_parent(result):
    assert result["verdict"] == "passed", result
    assert sorted(parent_reads()) == sorted([ac, cc])

edit(loads_c, Seed(result["action"], b.spec), previous=after, on_verdict=check_new_parent)

# A failure after loading C must revalidate C as well as A, even though the
# edited source previously checked against A alone. Exercise both verdict paths.
for suffix, detail in (
    (b'\nTheorem after_parent_load:\n  T\nProof\n  FAIL_TAC "proof after parent load"\nQED\n',
     "proof after parent load"),
    (b'\nval _ = raise Fail "ML after parent load";\n', "ML after parent load"),
):
    READS.unlink(missing_ok=True)
    failed_with_c = edit(loads_c + suffix, Seed(result["action"], b.spec), previous=after)
    assert failed_with_c["verdict"] == "failed" and detail in failed_with_c["detail"], failed_with_c
    assert sorted(parent_reads()) == sorted([ac, cc]), parent_reads()

assert edit(PASSED.replace(b"Ancestors A", b"Ancestors bool"), b)["reason"] == "dependencies_changed"

# Lose both paths to C's signature after hydration. The first run catches the
# failed load and would pass. The full install restores C for the retry.
caught_source = PASSED.replace(
    b'val _ = if false then load ("../../../obj/src/C" ^ "Theory") else ();',
    b'''val _ = if false then
  let
    val c_module = "../../../obj/src/C" ^ "Theory"
    val _ =
      if OS.FileSys.access (c_module ^ ".removed", []) then ()
      else (TextIO.closeOut (TextIO.openOut (c_module ^ ".removed"));
            OS.FileSys.remove (c_module ^ ".ui");
            OS.FileSys.remove ("../../../obj/src/.hol/objs/C" ^ "Theory.ui"))
    val c_loaded = (load ("../../../obj/src/C" ^ "Theory"); true) handle _ => false
  in
    if c_loaded then ignore (save_thm ("loaded_after_rerun", TRUTH))
    else OS.Process.atExit (fn () =>
      if OS.FileSys.access ("holbuild-theory-parents.txt", []) then
        TextIO.closeOut (TextIO.openOut (c_module ^ ".first-run-exited"))
      else ())
  end
  else ();''',
)
failing_source = caught_source.replace(
    b'ignore (save_thm ("loaded_after_rerun", TRUTH))', b'raise Fail "loaded C after rerun"',
)
SCRIPT.write_bytes(failing_source)
failing_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(failing_seed, "caught-load-failure")
failing_edit = failing_source.replace(b"if false then\n  let", b"if true then\n  let")
failed_retry = edit(failing_edit, failing_seed, "caught-load-failure", previous=failing_source, check_hydrate_retry=True)
assert failed_retry["verdict"] == "failed" and "loaded C after rerun" in failed_retry["detail"], failed_retry
assert (ROOT / "caught-load-failure/action/.holbuild/obj/src/CTheory.first-run-exited").is_file()

SCRIPT.write_bytes(caught_source)
caught_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(caught_seed, "caught-load")
caught_load = caught_source.replace(b"if false then\n  let", b"if true then\n  let")
SCRIPT.write_bytes(caught_load)
rerun_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
SCRIPT.write_bytes(PASSED)
rerun_entry = seed_conflicting_manifest("caught-load", rerun_spec.action)
rerun_before = rerun_entry.read_bytes()
reran = edit(caught_load, caught_seed, "caught-load", previous=caught_source)
assert reran["verdict"] == "passed" and reran["publication"]["status"] == "ready", reran
assert reran["action"] == rerun_spec.action
objects = ROOT / "caught-load/action/.holbuild/obj/src"
assert (objects / "CTheory.removed").is_file()
assert b"loaded_after_rerun" in (objects / "BTheory.sig").read_bytes()
assert rerun_entry.read_bytes() != rerun_before
assert rerun_entry.read_bytes() == (ROOT / "remote" / "ac" / cache_key(rerun_spec.action)).read_bytes().split(
    b"manifest-text-v1\n", 1,
)[1]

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
hole_source = PASSED.replace(b"Theorem edited:\n  T\nProof\n  ALL_TAC >> simp[]",
                             b"Theorem edited:\n  T /\\ T\nProof\n  conj_tac >- cheat >- simp[]")
with_hole = edit(hole_source, Seed(off_host["action"], b.spec), "peer", previous=PASSED, check_release_order=True)
assert with_hole["verdict"] == "passed" and with_hole["publication"]["status"] == "ready", with_hole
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
skip_checkpoints = action_specs("--probes-may-follow", "--skip-checkpoints", "BTheory")["editcheck:BTheory"]
changed_statement = PASSED.replace(b"Theorem edited:\n  T", b"Theorem edited:\n  T /\\ T")
build(b, "checkpoint-policy", expected=1)
offers = []
without_checkpoints = edit(changed_statement, skip_checkpoints, "checkpoint-policy", on_prepare=offers.append)
assert without_checkpoints["verdict"] == "passed", without_checkpoints
assert without_checkpoints["statistics"]["executions"] == 3, without_checkpoints
assert not offers, offers

legacy_text = (CAS / b.spec).read_bytes().replace(b"\naction-text\n", b"\noption theorem-checkpoints=false\naction-text\n", 1)
legacy_key = sha256(legacy_text).hexdigest()
(CAS / legacy_key).write_bytes(legacy_text)
legacy = Seed(b.action, legacy_key)
build(legacy, "legacy-checkpoint-policy", expected=1)
without_theorem_checkpoints = edit(changed_statement, legacy, "legacy-checkpoint-policy", on_prepare=offers.append)
assert without_theorem_checkpoints["verdict"] == "passed" and not offers, (without_theorem_checkpoints, offers)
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
    decline = EditCheckResult(
        result["verdict"], result["file"], result["record"], result["execution_rows"], action=result["action"],
    )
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

# Give the generation check a state this checkout just used.
before_generation = edit(below, b, "stale-fail")
assert before_generation["verdict"] == "failed" and before_generation["statistics"]["executions"] == 1, before_generation
generation = ROOT / "stale-fail" / "action-locks" / "manifests.generation"
generation.write_text("new generation")
replaced_local = edit(below + b"\n", Seed(before_generation["action"], b.spec), "stale-fail", previous=below)
assert replaced_local["reason"] == "cone_changed", replaced_local
assert replaced_local["statistics"]["executions"] == 0, replaced_local

build(b, "stale-miss", expected=1)
local_manifest = ROOT / "stale-miss" / "actions" / a.action / "manifest"
assert local_manifest.is_file()
parent.unlink()
miss = edit(below, b, "stale-miss")
assert miss["verdict"] == "declined" and miss["reason"] == "parent_changed", miss
assert not local_manifest.exists()
parent.write_bytes(replacement)

build(b, "stale-miss", expected=1)
published = local_manifest.read_bytes()
refused_get = CONTROL / f"ac-get-status-{ac}"
refused_get.write_text("403")
try:
    unreadable = edit(below, b, "stale-miss")
    assert unreadable["verdict"] == "declined" and unreadable["reason"] == "parent_changed", unreadable
    assert local_manifest.read_bytes() == published
finally:
    refused_get.unlink()

build(b, "stale-miss", expected=1)
wait_for_source_views("stale-miss")
parent.unlink()
with hold_edit_at_parent_get(below, b, "stale-miss") as pending:
    new_text = first_parent.split(b"manifest-text-v1\n", 1)[1]
    assert local_manifest.read_bytes() != new_text
    new_manifest = local_manifest.with_suffix(".replacement")
    new_manifest.write_bytes(new_text)
    new_manifest.replace(local_manifest)
raced = pending.result()
assert raced["verdict"] == "declined" and raced["reason"] == "parent_changed", raced
assert local_manifest.read_bytes() == new_text
parent.write_bytes(replacement)

output_header = b"""
fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["replayed"];
val _ = Theory.register_hook ("write replayed output", fn TheoryDelta.ExportTheory "B" =>
  if true then TextIO.closeOut (TextIO.openOut "replayed")
  else if false then (OS.Process.sleep (Time.fromMilliseconds 20); raise Fail "extra output hook failed")
  else () | _ => ());
"""
# A plain ML header leaves export to the generated exporter.
with_output = ORIGINAL.replace(
    b"Theory B\nAncestors A\n",
    b'open HolKernel Parse boolLib bossLib ATheory;\nval _ = Theory.new_theory "B";\n' + output_header,
)
SCRIPT.write_bytes(with_output)
output_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(output_seed, "stale-fail", expected=1)
output_result = edit(with_output.replace(b'FAIL_TAC "original failure"', b"simp[]"), output_seed,
                     "stale-fail", previous=with_output)
assert output_result["verdict"] == "passed", output_result
assert output_result["statistics"]["executions"] == 3, output_result
assert output_result["publication"]["status"] == "ready", output_result
assert set(output_result["publication"]["outputs"]["extras"]) == {"replayed"}
without_output = with_output.replace(b'FAIL_TAC "original failure"', b"simp[]").replace(
    b'if true then TextIO.closeOut', b'if false then TextIO.closeOut',
)
missing = edit(without_output, output_seed, "stale-fail", previous=with_output)
assert missing["verdict"] == "passed", missing
assert missing["publication"]["status"] == "not_stored", missing
assert "did not produce declared extra output: replayed" in missing["publication"]["error"], missing
assert not (ROOT / "remote" / "ac" / cache_key(missing["action"])).exists()

bad_export = without_output.replace(b'else if false then (OS.Process.sleep', b'else if true then (OS.Process.sleep')
exported = edit(bad_export, output_seed, "stale-fail", previous=with_output)
assert exported["verdict"] == "passed", exported
assert exported["publication"]["status"] == "not_stored", exported
assert "extra output hook failed" in exported["publication"]["error"], exported
assert exported["publication"]["phases_ms"]["export"] >= 20, exported
assert not (ROOT / "remote" / "ac" / cache_key(exported["action"])).exists()

# An ordinary worker recheck records the declaration even with proof steps disabled.
slow_declaration = b"val _ = OS.Process.sleep (Time.fromMilliseconds 120);"
for options in ((), ("--skip-proof-steps",)):
    plain = (
        b'val _ = if isSome (#lookupStruct PolyML.globalNameSpace "HolbuildProofRuntime")\n'
        b'        then raise Fail "plain recheck installed proof runtime" else ();\n'
        if options else b""
    )
    text = (
        b"Theory Timing\nAncestors bool\n\n" + plain + slow_declaration
        + b"\nTheorem timing_example:\n  T\nProof\n  simp[]\nQED\n"
    )
    (PROJECT / "src/TimingScript.sml").write_bytes(text)
    seed = action_specs(*options, "TimingTheory")["editcheck:TimingTheory"]
    run = subprocess.run(
        [BINARY, "--remote-cache", REMOTE, "exec-action", seed.spec, "--checkout", CHECKOUT,
         "--cache-limit-gb", "100"],
        env={**os.environ, "HOLBUILD_CACHE": str(ROOT / "checkpoint-policy"),
             "HOLBUILD_REMOTE_PREPARATION_TRACE": "ordinary", "HOLBUILD_REMOTE_PREPARATION_RECHECK": "1"},
        capture_output=True, text=True, timeout=90,
    )
    assert run.returncode == 0, run.stdout + run.stderr
    assert not any(line.startswith(EDIT_TIMING_PREFIX) for line in run.stderr.splitlines()), run.stderr
    trace = [json.loads(line.removeprefix(TIMING_PREFIX)) for line in run.stderr.splitlines()
             if line.startswith(TIMING_PREFIX)]
    checked, = (row for row in trace if row["event"] == "checked")
    rows = [row for chunk in trace if chunk["event"] == "declarations" for row in chunk["rows"]]
    assert checked["attempt"] == "ordinary" and checked["prefix_complete"] and checked["declarations"] == len(rows), trace
    recorded, = (row for row in rows if row["start"] == text.index(slow_declaration))
    assert recorded["finished"] and recorded["elapsed_us"] >= 100_000, recorded

print("PASS edit checks resume, bind source and revalidate only the parents before each verdict")


additional = b"""
Theorem another:
  T
Proof
  MP_TAC edited >> FAIL_TAC "second failure"
QED

Theorem last:
  T ==> ((0:num) = 0 /\\ (1:num) = 1)
Proof
  disch_tac >> CONJ_TAC >> FAIL_TAC "third failure"
QED
"""
SCRIPT.write_bytes(ORIGINAL)
build(b, "scan", expected=1)
scan_objects = ROOT / "scan/action/.holbuild/obj/src"
for path in (scan_objects / "CTheory.ui", scan_objects / ".hol/objs/CTheory.ui"):
    path.unlink(missing_ok=True)
scan_source = ORIGINAL.replace(b"original failure", b"first scanned failure").replace(
    b"if false then load", b"if true then load",
).replace(b"Theorem edited:", b"val first_checked = ref false;\n\nTheorem edited:")
scan_reports = []
scan_points = []


def scan_point(frame):
    assert frame["failure_index"] == len(scan_points) < len(scan_reports), frame
    tags = dict(field.split("=", 1) for field in frame["handle"].split("\t")[1:])
    assert tags["state"] == "saved" and tags["decl"] == scan_reports[frame["failure_index"]]["theorem"], tags
    generation = ROOT / "scan" / "checkpoint-store" / tags["family"] / f"{tags['point']}.{tags['gen']}.gen"
    assert generation.is_file(), generation
    scan_points.append(tags["kind"])


scan = edit(
    scan_source + additional, b, "scan", goal_differences=True,
    request_extra=b"scan_failures=5\n", on_failure=scan_reports.append,
    on_point=scan_point,
)
assert scan["verdict"] == "failed" and scan["scan_stop"] == "end_of_file", scan
assert [(row["theorem"], row["assumed"]) for row in scan_reports] == [
    ("edited", []), ("another", ["edited"]), ("last", ["edited", "another"]),
], scan_reports
assert scan["additional_failures"] == scan_reports[1:], scan
assert "holbuild goal 2 of 2:" in scan_reports[-1]["goal_log"], scan_reports[-1]
assert "holbuild goal 1 of 2:" not in scan_reports[-1]["goal_log"], scan_reports[-1]
assert scan["handles"]
assert scan_points == ["failed", "scan-failed", "scan-failed"], scan_points

SCRIPT.write_bytes(scan_source + additional)
scan_spec = action_specs("--probes-may-follow", "--scan-failures", "5", "--goal-differences", "BTheory")["editcheck:BTheory"]
assert scan["registered"] == {"input_key": scan_spec.action, "spec_sha256": scan_spec.spec}

ordinary_source = (scan_source + additional).replace(
    b'FAIL_TAC "first scanned failure"', b"(fn goal => (first_checked := true; simp[] goal))",
).replace(
    b'MP_TAC edited >> FAIL_TAC "second failure"',
    b'(fn goal => if !first_checked then FAIL_TAC "ordinary second failure" goal '
    b'else FAIL_TAC "reused diagnostic assumption" goal)',
)
SCRIPT.write_bytes(ordinary_source)
ordinary_spec = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
SCRIPT.write_bytes(scan_source + additional)
ordinary_edit = edit(ordinary_source, scan_spec, "scan", previous=scan_source + additional)
assert ordinary_edit["registered"] == {"input_key": ordinary_spec.action, "spec_sha256": ordinary_spec.spec}
SCRIPT.write_bytes(ORIGINAL)
assert ordinary_edit["verdict"] == "failed" and "ordinary second failure" in ordinary_edit["detail"], ordinary_edit

diagnostic = f'\nval _ = print "Cannot find file {scan_objects}/CTheory.ui\\n";\n'.encode()
after_failure_reports = []
after_failure = edit(
    scan_source + diagnostic + additional, b, "scan",
    request_extra=b"scan_failures=5\n", on_failure=after_failure_reports.append,
)
assert after_failure["verdict"] == "failed" and after_failure["scan_stop"] == "end_of_file", after_failure
assert [report["theorem"] for report in after_failure_reports] == ["edited", "another", "last"]

fork_only_printer = b"""
val _ =
  let val proof_pid = Posix.ProcEnv.getpid ()
  in ignore (Parse.temp_add_user_printer ("fork_only_interrupt", ``T``,
       fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
         if Posix.ProcEnv.getpid () = proof_pid then smpp.add_string "rendered in proof process"
         else raise Interrupt))
  end;
"""
preview_source = ORIGINAL.replace(b"Theorem edited:", fork_only_printer + b"Theorem edited:")
preview_base = preview_source.replace(b"else raise Interrupt", b'else smpp.add_string "seed probe preview"')
SCRIPT.write_bytes(preview_base)
preview_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(preview_seed, "scan", expected=1)
SCRIPT.write_bytes(ORIGINAL)
preview_reports = []
preview_stopped = edit(
    preview_source + additional, preview_seed, "scan", previous=preview_base,
    request_extra=b"scan_failures=5\n", on_failure=preview_reports.append,
)
assert [report["theorem"] for report in preview_reports] == ["edited"], (preview_stopped, preview_reports)
[preview_report] = preview_reports
assert "rendered in proof process" in preview_report["goal_log"], preview_report
assert preview_stopped["verdict"] == "failed" and preview_stopped["scan_stop"] == "interrupted", preview_stopped
assert preview_stopped["additional_failures"] == [], preview_stopped
assert any("\tstate=saved\t" in handle for handle in preview_stopped["handles"]), preview_stopped

interrupting_printer = b"""
val _ = Parse.temp_add_user_printer ("interrupted_scan", ``T``,
  fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => raise Interrupt);
"""
timing_out = additional.replace(b'MP_TAC edited >> FAIL_TAC "second failure"',
                               b"(fn g => (while true do (); ALL_TAC g))")
timed_seed = action_specs("--probes-may-follow", "--tactic-timeout", "0.5", "BTheory")["editcheck:BTheory"]
build(timed_seed, "scan", expected=1)

for script, seed, reason, evidence in (
    (interrupting_printer + additional, b, "interrupted", "goal rendering was interrupted"),
    (timing_out, timed_seed, "tactic_timeout", "holbuild tactic timeout"),
):
    delayed_reports = []

    def delay_terminal_report(report):
        delayed_reports.append(report)
        if report["theorem"] == "another":
            # Keep the bridge ACK pending past the child's five-second deadline.
            sleep(5.2)

    stopped = edit(
        scan_source + script, seed, "scan",
        request_extra=b"scan_failures=5\n", on_failure=delay_terminal_report,
    )
    assert [row["theorem"] for row in delayed_reports] == ["edited", "another"], delayed_reports
    assert evidence in delayed_reports[-1]["error"] + delayed_reports[-1]["goal_log"], delayed_reports
    assert stopped["scan_stop"] == reason, stopped
    assert stopped["additional_failures"] == delayed_reports[1:], stopped

scan_specs = action_specs("--scan-failures", "5", "BTheory")
assert "editcheck:BTheory" in scan_specs, scan_specs

# A marked ordinary seed can carry a tool cache. The failed edit must
# retain its seed's tools and report the scan rather than decline.
SCRIPT.write_bytes(ORIGINAL)
tool_seed = action_specs("--probes-may-follow", "--tool-cache", "scan-tools", "BTheory")["editcheck:BTheory"]
build(tool_seed, "scan", expected=1)
tool_reports = []
tool_source = scan_source.replace(
    b"val first_checked =",
    b'val _ = valOf (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");\nval first_checked =',
) + additional
tool_scan = edit(tool_source, tool_seed, "scan", request_extra=b"scan_failures=5\n",
                 on_failure=tool_reports.append)
assert tool_scan["verdict"] == "failed" and tool_scan["scan_stop"] == "end_of_file", tool_scan
assert [report["theorem"] for report in tool_reports] == ["edited", "another", "last"], tool_reports
assert tool_scan["additional_failures"] == tool_reports[1:], tool_scan
tool_spec = Seed(tool_scan["registered"]["input_key"], tool_scan["registered"]["spec_sha256"])
assert b"option tool-cache=scan-tools" in (CAS / tool_spec.spec).read_bytes()
tool_result = ROOT / "tool-scan-ordinary.result"
build(tool_spec, "scan", expected=4, options=("--scan-frames", "--result", str(tool_result)))
assert "detail=scan-failures excludes a persistent tool cache for ordinary builds" in tool_result.read_text()


# The checked theorem's suffix timing survives in the next revision.
# Preparation must still use the full timing of a later declaration.
later = b"\nval _ = OS.Process.sleep (Time.fromMilliseconds 0);\n"
from_seed = ORIGINAL + later
SCRIPT.write_bytes(from_seed)
timing_seed = action_specs("--probes-may-follow", "BTheory")["editcheck:BTheory"]
build(timing_seed, "prepare-timing", expected=1)
broken = from_seed + b"\n(* below the failed proof *)\n"
failed = edit(broken, timing_seed, "prepare-timing", previous=from_seed, prepare=False)
assert failed["verdict"] == "failed", failed
completed = PASSED + later
resumed = edit(completed, Seed(failed["action"], timing_seed.spec), "prepare-timing", previous=broken,
               check_failed_point_timing=True, prepare=False)
assert resumed["verdict"] == "passed", resumed
offers = []
before = os.environ.pop("HOLBUILD_CHECKPOINT_EVERY_CONTEXT", None)
try:
    latest = edit(PASSED + later.replace(b"Milliseconds 0", b"Milliseconds 160"),
                  Seed(resumed["action"], timing_seed.spec), "prepare-timing", previous=completed,
                  on_prepare=offers.append)
finally:
    if before is not None:
        os.environ["HOLBUILD_CHECKPOINT_EVERY_CONTEXT"] = before
assert latest["verdict"] == "passed", latest
offer, = offers
index, = (ROOT / "prepare-timing" / "checkpoint-store").glob("checked-index.lease/*/current")
pending = index.read_text().splitlines()
untimed, = (line for line in pending if line.startswith("untimed="))
partial, = [int(at) for at in untimed.removeprefix("untimed=").split(",")]
assert partial == PASSED.index(b"Theorem edited:"), untimed
replay_preparation(offer, "prepare-timing")
kept = [line.split() for line in index.read_text().splitlines() if line.startswith("context-ref ")]
assert any(int(row[2]) > len(PASSED) for row in kept), kept


def exercise_edited_proof_replay():
    prefix = b"(fn goal => (OS.Process.sleep (Time.fromMilliseconds 160); ALL_TAC goal))"
    previous = PASSED.replace(b"ALL_TAC >> simp[]", prefix + b" >> simp[]")
    changed = previous.replace(b'>> simp[]', b'>> FAIL_TAC "late edited tactic"')
    SCRIPT.write_bytes(previous)
    try:
        seed = action_specs("--probes-may-follow", "--skip-checkpoints", "BTheory")["editcheck:BTheory"]
        build(seed, "replay-prefix")
        result = edit(changed, seed, "replay-prefix", previous=previous, prepare=False)
        assert result["verdict"] == "failed" and "late edited tactic" in result["detail"], result
        assert "used_state" not in result and result["statistics"]["executions"] == 3, result
        replay = result["statistics"]["phases_ms"]["replay"]
        print(f"edit replay including unchanged tactic: {replay} ms", flush=True)
        assert replay >= 150, result["statistics"]
    finally:
        SCRIPT.write_bytes(ORIGINAL)


exercise_edited_proof_replay()


def exercise_scan_replay_without_save_wait():
    build(b, "replay-prefix", expected=1)
    with tempfile.TemporaryDirectory(dir=ROOT, prefix="scan-save-") as directory, ThreadPoolExecutor(1) as thread:
        pause = Path(directory)
        variable = "HOLBUILD_TEST_FAILED_PREFIX_SAVE_PAUSE"
        os.environ[variable] = directory
        try:
            reports = []
            scanned = thread.submit(
                edit, ORIGINAL + additional, b, "replay-prefix", prepare=False,
                request_extra=b"scan_failures=5\n", on_failure=reports.append,
            )
            try:
                deadline = monotonic() + 10
                while not (pause / "reached").exists() and not scanned.done() and monotonic() < deadline:
                    sleep(0.01)
                assert (pause / "reached").exists(), "first scanned failure did not reach its forked save"
                sleep(1.2)
            finally:
                (pause / "release").touch()
            result = scanned.result()
        finally:
            del os.environ[variable]
    assert result["verdict"] == "failed" and result["scan_stop"] == "end_of_file", result
    assert [row["theorem"] for row in reports] == ["edited", "another", "last"], reports
    replay = result["statistics"]["phases_ms"]["replay"]
    print(f"edit replay with a paused scan save: {replay} ms", flush=True)
    assert replay < 1000, result["statistics"]


exercise_scan_replay_without_save_wait()


def check_edit_cache_sweep(seed: Seed) -> None:
    cache = "edit-cache-sweep"
    build(seed, cache, expected=1)
    locks = ROOT / cache / "locks"
    stamp = locks / "worker-cache-cap-v3.state"
    for name, floor, hold_lock in (("free", 1, False), ("held", 1, True), ("disabled", 0, False)):
        stamp.unlink(missing_ok=True)
        with (locks / "gc.lock").open("a") as lock:
            if hold_lock:
                fcntl.lockf(lock, fcntl.LOCK_EX)

            def check_verdict(_) -> None:
                assert stamp.exists() == (floor == 0), f"{name}: unexpected pre-verdict cache sweep"
                if hold_lock:
                    fcntl.lockf(lock, fcntl.LOCK_UN)

            source = below + f"\n(* sweep {name} *)\n".encode()
            result = edit(source, seed, cache, on_verdict=check_verdict, prepare=False, cache_min_free_gb=floor)
        assert result["verdict"] == "failed", result
        assert stamp.is_file(), f"{name}: the edit did not measure the cache"


check_edit_cache_sweep(b)


def check_edit_cache_cap(seed: Seed) -> None:
    sibling = "edit-cap-sibling"
    command(sibling, "exec-action", "0" * 64, "--cache-limit-gb", "100", expected=4)
    locks = ROOT / sibling / "locks"
    stamp = locks / "worker-cache-cap-v3.state"
    assert stamp.is_file(), "the sibling did not publish a shared measurement"
    disk = os.statvfs(ROOT)
    room = disk.f_bavail * disk.f_frsize >= 1024 ** 3 and (disk.f_files == 0 or disk.f_favail >= 65536)
    observed = []
    for limit in (0, 100):
        cache = f"edit-cap-{limit}"
        blob = ROOT / cache / "blobs" / "private"
        blob.parent.mkdir(parents=True)
        if limit:
            (ROOT / cache / "locks").symlink_to(locks)
        with blob.open("wb") as file:
            file.truncate((limit + 1) * 1024 ** 3)
        before_verdict = []
        # The stale seed reaches the real edit bridge without a linked toolchain cache.
        result = edit(below, seed, cache, record=replace(RECORD, theory="editcheck:CTheory"),
                      on_verdict=lambda _: before_verdict.append(blob.exists()),
                      prepare=False, cache_limit_gb=limit, cache_min_free_gb=1)
        assert result["reason"] == "stale_seed", result
        observed.append((limit, before_verdict, blob.exists()))
    assert observed == [(0, [False], False), (100, [room], False)], observed


check_edit_cache_cap(b)
