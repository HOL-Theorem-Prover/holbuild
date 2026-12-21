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
sed 's/Theory First/Theory Race/; s/Theorem first:/Theorem race:/' "$tmp/a/src/FirstScript.sml" > "$tmp/a/src/RaceScript.sml"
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
for checkout, target in (("a", "First"), ("a", "Race"), ("a", "Equal"), ("b", "Different")):
    doc = load_plan(subprocess.check_output([
        *base, "--source-dir", checkout, "plan", "--json", "--plan-deps-out", target + ".deps",
        "--load-index-out", target + ".loads", target + "Theory",
    ], timeout=60))
    node = next(node for node in doc["nodes"] if node["target"])
    Path(target + ".descriptor").write_text(node["descriptor"])
    plans[target] = doc["plan_deps_key"]


def command(checkout, target, portable):
    flags = ["run-theory", "--event-fd", "1", "--descriptor", target + ".descriptor", "--force=theory"]
    if portable:
        return [*base, *flags, "--cone-index-dir", "cones", "--plan-deps-key", plans[target],
                "--plan-deps", target + ".deps", "--load-index", target + ".loads"]
    return [*base, "--source-dir", checkout, *flags]


def install(checkout, target, portable):
    run = subprocess.run(command(checkout, target, portable), text=True, capture_output=True, timeout=60)
    assert run.returncode == 0, (run.stdout, run.stderr)


manifest = root / ".holbuild/obj/src/Binding.uo"
remapped = manifest.parent / ".hol/objs" / manifest.name
ready, release = root / "loaded", root / "release"
os.mkfifo(ready)
os.mkfifo(release)
for change in (False, True):
    # Separate targets share the artifact root. Hold the first child before loading,
    # then let it read the live library while the other binding is installed.
    with subprocess.Popen([
        *command("a", "Race" if change else "First", True), "--tool-cache-dir", str(root / "tools"), "--control-fd", "0",
    ], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        env={**os.environ, "HOLBUILD_TEST_LOAD_READY": str(ready), "HOLBUILD_TEST_LOAD_RELEASE": str(release)}) as proc:
        ready_fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
        release_fd = os.open(release, os.O_RDWR | os.O_NONBLOCK)
        try:
            assert select.select([proc.stdout], [], [], 30)[0], "no tool-cache request"
            request = json.loads(proc.stdout.readline())
            assert request["type"] == "tool_cache_need", request
            binding_a = manifest.read_bytes()
            assert remapped.read_bytes() == binding_a
            install("b" if change else "a", "Different" if change else "Equal", False)
            proc.stdin.write(json.dumps({"type": "tool_cache_ready", "key": request["key"], "found": False}) + "\n")
            proc.stdin.flush()
            assert select.select([ready_fd], [], [], 30)[0], "first child did not load its library"
            assert os.read(ready_fd, 4096) == (b"b\n" if change else b"a\n")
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
    else:
        assert proc.returncode == 0 and events[-1]["type"] == "outputs", (events, stderr)
PY
