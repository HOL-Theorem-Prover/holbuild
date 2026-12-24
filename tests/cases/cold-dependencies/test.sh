#!/usr/bin/env bash
# A first check in an empty project root installs every dependency or none, and keeps its load index whole.
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
project=$tmp/project
write_simple_project "$project" cold-dependencies
link_hol_toolchain_cache "$tmp/cache"

writes() {
  cat >> "$project/src/$1Script.sml" <<SML

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["$2"];
val _ = let val out = TextIO.openOut "$2"
        in TextIO.output (out, "$1\n"); TextIO.closeOut out end;
SML
}
write_action_theorem "$project" A0 bool a0 "simp[]"
for i in 1 2 3 4 5 6; do write_action_theorem "$project" "A$i" "A$((i - 1))" "a$i" "simp[]"; done
write_action_theorem "$project" Early A0 early "simp[]"
writes Early early.txt
write_action_theorem "$project" Side bool side "simp[]"
write_action_theorem "$project" Writer "A6 Side" writer "simp[]"
writes Writer writer.txt
write_action_theorem "$project" Target "Early Writer" target "simp[]"

"$HOLBUILD_BIN" --cache-dir "$tmp/cache" --source-dir "$project" buildhol > "$tmp/holdir"
(cd "$project" && "$HOLBUILD_BIN" --cache-dir "$tmp/cache" build TargetTheory)
python3 - "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$tmp" <<'PY'
import json
from machine_plan import load_plan, run_cli
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time

binary, tmp = sys.argv[1:]
work = Path(tmp)
project = work / "project"
cache = work / "cache"
holdir = (work / "holdir").read_text().strip()
deps_file = work / "plan-deps"
load_index = work / "load-index"
plan = load_plan(run_cli([binary, "--cache-dir", str(cache), "plan", "--json", "--plan-deps-out", str(deps_file),
                          "--load-index-out", str(load_index), "TargetTheory"], project))
target = next(node for node in plan["nodes"] if node["target"])
descriptor = work / "descriptor"
descriptor.write_text(target["descriptor"])
input_keys = {record["key"].split("\0")[-1]: record["input_key"] for record in plan["records"]}
index_key = plan["load_index_key"]
SOURCE = Path("src/TargetScript.sml")
seed_index = ["--load-index", str(load_index)]


def command(cones, cache_dir, *args):
    return [binary, "--cache-dir", str(cache_dir), "run-theory", "--event-fd", "1", "--holdir", holdir,
            "--descriptor", str(descriptor), "--cone-index-dir", str(cones),
            "--plan-deps-key", plan["plan_deps_key"], "--plan-deps", str(deps_file), "--write-cone-index", *args]


def run(root, cones, *args, cache_dir=cache, expected=0):
    result = subprocess.run(command(cones, cache_dir, *args), cwd=root, capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events


def fresh_root(name):
    root = work / name
    (root / "src").mkdir(parents=True)
    shutil.copy(project / SOURCE, root / SOURCE)
    return root


def private_cache(name):
    copy = work / name
    copy.mkdir()
    (copy / "hol-toolchains").symlink_to(cache / "hol-toolchains", target_is_directory=True)
    for directory in ("actions", "blobs", "toolchain-trust"):
        shutil.copytree(cache / directory, copy / directory)
    return copy


def installed(root):
    """What ROOT's build directory holds, with ROOT's own path taken out."""
    return {path.relative_to(root): path.read_bytes().replace(bytes(root), b"<root>")
            for path in (root / ".holbuild/obj").rglob("*")
            if path.is_file() and path.suffix in (".dat", ".sig", ".sml", ".ui", ".uo")}


def blob(cache_dir, theory, kind):
    rows = (cache_dir / "actions" / input_keys[theory] / "manifest").read_text().splitlines()
    sha, = [row.split()[2] for row in rows if row.startswith(f"blob {kind} ")]
    return cache_dir / "blobs" / sha


def damaged(cache_dir, theory, kind):
    path = blob(cache_dir, theory, kind)
    text = path.read_bytes()
    path.unlink()
    path.write_bytes(bytes([text[0] ^ 1]) + text[1:])


built = installed(project)
root, cones = fresh_root("root"), work / "cones"
old_index = cones / "loads" / index_key / "modules"
old_index.mkdir(parents=True)
(old_index / "A0Theory").write_text("another version's row\n")
first = run(root, cones, *seed_index)
assert [event["type"] for event in first] == ["cone_index", "deps_loaded", "verdict", "outputs"], first
assert installed(root) == built
assert (root / "src/early.txt").read_text() == "Early\n" and (root / "src/writer.txt").read_text() == "Writer\n"
table = cones / "load-tables" / index_key
assert table.read_bytes() == load_index.read_bytes()
assert (old_index / "A0Theory").read_text() == "another version's row\n"
receipt = next(event for event in first if event["type"] == "cone_index")

# A dependency that is missing or damaged leaves none of the others' files.
for name, spoil in {"missing-early": lambda copy: blob(copy, "A2Theory", "dat").unlink(),
                    "missing-late": lambda copy: blob(copy, "SideTheory", "sig").unlink(),
                    "missing-record": lambda copy: shutil.rmtree(copy / "actions" / input_keys["A4Theory"]),
                    "damaged-dat": lambda copy: damaged(copy, "A5Theory", "dat"),
                    "damaged-sml": lambda copy: damaged(copy, "A0Theory", "sml")}.items():
    bad_cache, bad_root = private_cache(f"{name}-cache"), fresh_root(name)
    spoil(bad_cache)
    failed = run(bad_root, cones, cache_dir=bad_cache, expected=3)
    assert [event["type"] for event in failed] == ["failed"] and failed[-1]["missing"], (name, failed)
    assert not installed(bad_root), (name, installed(bad_root).keys())

# The root still works, for a full plan too.
shutil.copytree(project / "src", bad_root / "src", dirs_exist_ok=True)
shutil.copy(project / "holproject.toml", bad_root)
run_cli([binary, "--cache-dir", str(cache), "build", "TargetTheory"], bad_root)
assert installed(bad_root) == built

# Side's record gives the files of a changed Side, which Writer was not built with.
changed = work / "changed"
shutil.copytree(project / "src", changed / "src")
shutil.copy(project / "holproject.toml", changed)
side = changed / "src/SideScript.sml"
side.write_text(side.read_text().replace("Theorem side:\n  T\n", "Theorem side:\n  T /\\ T\n"))
swapped = private_cache("swapped-cache")
run_cli([binary, "--cache-dir", str(swapped), "build", "SideTheory"], changed)
side_plan = load_plan(run_cli([binary, "--cache-dir", str(swapped), "plan", "--json", "SideTheory"], changed))
side_key = next(node["input_key"] for node in side_plan["nodes"] if node["target"])
assert side_key != input_keys["SideTheory"]
manifest = swapped / "actions" / input_keys["SideTheory"] / "manifest"
manifest.write_text((manifest.parent.parent / side_key / "manifest").read_text().replace(
    side_key, input_keys["SideTheory"]))
(root / "src/writer.txt").write_text("edited\n")
failed = run(root, cones, cache_dir=swapped, expected=3)
assert "parent outputs changed for WriterTheory" in failed[-1]["detail"], failed
left = {path.stem.removesuffix("Theory") for path in installed(root) if path.suffix == ".dat"}
assert left <= {"Early", "Target"}, left
assert (root / "src/early.txt").read_text() == "Early\n" and (root / "src/writer.txt").read_text() == "edited\n"

# A cancel while one install waits: the others finish, then all go.
gated, cancelled_root = private_cache("gated-cache"), fresh_root("cancelled")
gate = gated / "actions" / input_keys["SideTheory"] / "manifest"
record = gate.read_text()
gate.unlink()
os.mkfifo(gate)
with subprocess.Popen(command(cones, gated, "--control-fd", "0"), cwd=cancelled_root, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
    try:
        deadline = time.monotonic() + 30
        while not list(cancelled_root.rglob("A6Theory.uo")):
            assert proc.poll() is None and time.monotonic() < deadline, "the other dependencies were not installed"
            time.sleep(0.01)
        proc.stdin.write('{"type": "cancel"}\n')
        proc.stdin.flush()
        # The run closes its end once it has read the cancel.
        closed = select.poll()
        closed.register(proc.stdin, 0)
        assert closed.poll(30_000), "the cancel was not read"
        with gate.open("w") as waiting:
            replacement = gate.with_name("replacement")
            replacement.write_text(record)
            replacement.rename(gate)
            waiting.write(record)
        proc.stdin = None
        stdout, stderr = proc.communicate(timeout=30)
    finally:
        if proc.poll() is None:
            proc.kill()
assert proc.returncode == 3 and json.loads(stdout.splitlines()[-1])["type"] == "abandoned", (stdout, stderr)
assert not installed(cancelled_root), installed(cancelled_root).keys()

# A cut-off or changed index is removed, and the next run given it writes it again.
whole = load_index.read_bytes()
for spoilt in (whole[:-1], whole[: len(whole) // 2], b"", whole.replace(b"A3Theory", b"A3Theorx", 1)):
    table.write_bytes(spoilt)
    refused = run(root, cones, expected=3)
    assert refused[-1]["type"] == "incremental_fallback" and refused[-1]["reason"] == "invalid_cone", refused
    assert not table.exists()
    run(root, cones, *seed_index)
    assert table.read_bytes() == whole
table.write_bytes(whole[:-1])
run(root, cones, *seed_index)
assert table.read_bytes() == whole and installed(root) == built

# An index that cannot be put in place leaves nothing behind.
table.unlink()
(table / "in-the-way").mkdir(parents=True)
failed = run(root, cones, *seed_index, expected=3)
assert failed[-1]["type"] == "failed", failed
assert {path.name for path in table.parent.iterdir()} <= {index_key, f"{index_key}.lock"}
shutil.rmtree(table)
again = run(root, cones, *seed_index)
assert table.read_bytes() == whole and receipt in again, again
(work / "index").write_text(f"{index_key} {table}")
PY
LOAD_INDEX=$(cat "$tmp/index") poly -q --error-exit < "$SCRIPT_DIR/lookup.sml"
