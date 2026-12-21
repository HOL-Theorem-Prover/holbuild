#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/a" manifest-generation
write_simple_project "$tmp/b" manifest-generation
link_hol_toolchain_cache "$tmp/cache"
for binding in a b; do
  printf 'structure Binding = struct val name = "%s" end\n' "$binding" > "$tmp/$binding/src/Binding.sml"
done
cat > "$tmp/a/src/FirstScript.sml" <<'SML'
Theory First
Ancestors bool
Libs Binding

val _ = case OS.Process.getEnv "HOLBUILD_TEST_EXPECT_LIBRARY" of
    NONE => ()
  | SOME name => if Binding.name = name then () else raise Fail "unexpected library on retry";

val _ = case OS.Process.getEnv "HOLBUILD_TEST_LOAD_READY" of
    NONE => ()
  | SOME path =>
      let val out = TextIO.openOut path
          val _ = TextIO.output (out, Binding.name ^ "\n")
          val _ = TextIO.closeOut out
          val input = TextIO.openIn (valOf (OS.Process.getEnv "HOLBUILD_TEST_LOAD_RELEASE"))
      in ignore (TextIO.inputLine input); TextIO.closeIn input end;

Theorem first:
  T
Proof
  simp[]
QED
SML
write_action_theorem "$tmp/a" Equal "bool" equal_true "simp[]"
write_action_theorem "$tmp/b" Different "bool" different_true "simp[]"
for target in Race FullForced FullCapture; do
  sed "s/Theory First/Theory $target/" "$tmp/a/src/FirstScript.sml" > "$tmp/a/src/${target}Script.sml"
done
for target in MarkedDescriptor MarkedFull; do
  sed -e "s/Theory First/Theory $target/" -e '/^Theorem first:/i\val cheat = simp[];' \
    -e 's/^  simp\[\]$/  cheat/' "$tmp/a/src/FirstScript.sml" > "$tmp/a/src/${target}Script.sml"
done
for source in "$tmp/a/src/EqualScript.sml" "$tmp/b/src/DifferentScript.sml"; do
  sed '/^Ancestors bool/a\
Libs Binding
' "$source" > "$source.tmp"
  mv "$source.tmp" "$source"
done
holdir=$(cd "$tmp/a" && "$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
cd "$tmp"
python3 - "$HOLBUILD_BIN" "$holdir" <<'PY'
import json
import os
import select
import subprocess
import sys
from pathlib import Path

from machine_plan import load_plan

binary, holdir = sys.argv[1:]
root = Path.cwd()
base = [binary, "--cache-dir", str(root / "cache"), "--holdir", holdir]
plans = {}
marked_targets = {"MarkedDescriptor", "MarkedFull"}
targets = [("a", name) for name in ("First", "Race", "FullForced", "FullCapture", "Equal", *sorted(marked_targets))]
for checkout, target in [*targets, ("b", "Different")]:
    mark = ["--probes-may-follow"] if target in marked_targets else []
    doc = load_plan(subprocess.check_output([
        *base, "--source-dir", checkout, "plan", "--json", "--plan-deps-out", target + ".deps",
        "--load-index-out", target + ".loads", *mark, target + "Theory",
    ], timeout=60))
    node = next(node for node in doc["nodes"] if node["target"])
    Path(target + ".descriptor").write_text(node["descriptor"])
    plans[target] = doc["plan_deps_key"]


def command(checkout, target, portable, force=True):
    flags = ["run-theory", "--event-fd", "1", "--descriptor", target + ".descriptor"]
    if force:
        flags.append("--force=theory")
    if target in marked_targets and not portable:
        flags.append("--probes-may-follow")
    if portable:
        return [*base, *flags, "--cone-index-dir", "cones", "--plan-deps-key", plans[target],
                "--plan-deps", target + ".deps", "--load-index", target + ".loads",
                *(["--write-cone-index"] if target in marked_targets else [])]
    return [*base, "--source-dir", checkout, *flags]


def install(checkout, target, portable):
    run = subprocess.run(command(checkout, target, portable), text=True, capture_output=True, timeout=60)
    assert run.returncode == 0, (run.stdout, run.stderr)


def ready_reply(proc, kind, key):
    reply = json.dumps({"type": kind, "key": key, "found": False}) + "\n"
    proc.stdin.write(reply.encode())


manifest = root / ".holbuild/obj/src/Binding.uo"
remapped = manifest.parent / ".hol/objs" / manifest.name
ready, release = root / "loaded", root / "release"
os.mkfifo(ready)
os.mkfifo(release)
tool_cache = ["--tool-cache-dir", str(root / "tools")]
shared_store = root / "cache/checkpoint-store"
for target, portable, force in (("First", True, True), ("Race", True, True),
                                ("FullForced", False, True), ("FullCapture", False, False),
                                ("MarkedDescriptor", True, True), ("MarkedFull", False, True)):
    change = target != "First"
    run = [*command("a", target, portable, force), *tool_cache]
    stored_before = set(shared_store.glob("probe-deps-*/deps_loaded.save"))
    points_before = set(shared_store.glob("*/*.gen"))
    # Separate targets share the artifact root. Hold the first child before loading,
    # then let it read the live library while the other binding is installed.
    with subprocess.Popen([
        *run, "--control-fd", "0",
    ], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
        env={**os.environ, "HOLBUILD_TEST_LOAD_READY": str(ready), "HOLBUILD_TEST_LOAD_RELEASE": str(release)}) as proc:
        ready_fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
        release_fd = os.open(release, os.O_RDWR | os.O_NONBLOCK)
        try:
            while True:
                assert select.select([proc.stdout], [], [], 30)[0], "no tool-cache request"
                request = json.loads(proc.stdout.readline())
                if request["type"] == "module_need":
                    ready_reply(proc, "module_ready", request["key"])
                elif request["type"] != "cone_index":
                    break
            assert request["type"] == "tool_cache_need", request
            binding_a = manifest.read_bytes()
            assert remapped.read_bytes() == binding_a
            install("b" if change else "a", "Different" if change else "Equal", False)
            ready_reply(proc, "tool_cache_ready", request["key"])
            assert select.select([ready_fd], [], [], 30)[0], "first child did not load its library"
            assert os.read(ready_fd, 4096) == (b"b\n" if change else b"a\n")
            checkpoints = root / ".holbuild/checkpoints/manifest-generation/src"
            heaps = list(checkpoints.glob(f"{target}Script.sml.tools-*.deps/*/deps_loaded.save"))
            assert len(heaps) == 1 and Path(str(heaps[0]) + ".ok").is_file(), heaps
            if change:
                install("a", "Equal", True)
            assert manifest.read_bytes() == remapped.read_bytes() == binding_a
            os.write(release_fd, b"continue\n")
            stdout, stderr = proc.communicate(timeout=60)
        finally:
            os.close(ready_fd)
            os.close(release_fd)
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
    events = [json.loads(line) for line in stdout.splitlines()]
    if change:
        assert proc.returncode == 3 and events[-1]["kind"] == "infra", (events, stderr)
        assert "library load manifest changed" in events[-1]["detail"], events
        assert all(event["type"] not in ("verdict", "outputs") for event in events), events
        assert not any(heap.exists() or Path(str(heap) + ".ok").exists() for heap in heaps), heaps
        assert set(shared_store.glob("probe-deps-*/deps_loaded.save")) == stored_before
        assert set(shared_store.glob("*/*.gen")) == points_before
        retry_env = {**os.environ, "HOLBUILD_TEST_EXPECT_LIBRARY": "a"}
        retry = subprocess.run(run, env=retry_env,
                               text=True, capture_output=True, timeout=60)
        assert retry.returncode == 0, (retry.stdout, retry.stderr)
        retried = [json.loads(line) for line in retry.stdout.splitlines()]
        assert retried[-1]["type"] == "outputs", retried
        if target in marked_targets:
            verdict, = [event for event in retried if event["type"] == "verdict"]
            point = next(point for point in verdict["probe_points"] if "\tstate=saved" in point)
            assert set(shared_store.glob("*/*.gen")) - points_before
            Path("probe.sml").write_text('val _ = if Binding.name = "a" then () else raise Fail "wrong binding";\n')
            project = [] if portable else ["--source-dir", "a"]
            if portable:
                cone, = [event for event in retried if event["type"] == "cone_index"]
                policy = ["--cone-index-dir", "cones", "--deps-output-key", cone["deps_output_key"]]
            else:
                policy = ["--probes-may-follow"]
            probe = subprocess.run([
                *base, *project, "run-theory", "--event-fd", "1", "--descriptor", target + ".descriptor",
                *policy, *tool_cache, "--probe-point", point, "--probe-script", "probe.sml",
            ], env=retry_env, text=True, capture_output=True, timeout=60)
            assert probe.returncode == 0, (probe.stdout, probe.stderr)
    else:
        assert proc.returncode == 0 and events[-1]["type"] == "outputs", (events, stderr)
PY
