#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
write_simple_project "$tmp/project" incremental-run-theory
link_hol_toolchain_cache "$tmp/cache"
cd "$tmp/project"

write_action_theorem "$PWD" Parent "bool" parent_true "simp[]"
mkdir data
printf '%s\n' fixture > data/value
cat > src/LocalLib.sml <<'SML'
structure LocalLib = struct val used = true end
SML
cat > src/TargetScript.sml <<'SML'
Theory Target
Ancestors Parent
Libs LocalLib

fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["../data/value"];
val true = LocalLib.used;
val delayed_load = load;
fun slow tac goal = (OS.Process.sleep (Time.fromMilliseconds 50); tac goal);
val _ = TextIO.closeIn (TextIO.openIn "../data/value");

Theorem first: T
Proof
  slow (simp[])
QED

Theorem last: T
Proof
  slow (simp[])
QED
SML

holdir=$("$HOLBUILD_BIN" --cache-dir "$tmp/cache" buildhol)
"$HOLBUILD_BIN" --cache-dir "$tmp/cache" build ParentTheory
python3 - "$HOLBUILD_BIN" "$tmp" "$holdir" <<'PY'
import hashlib
import json
import subprocess
import sys
from pathlib import Path

binary, work, holdir = sys.argv[1:]
work = Path(work)
cache = work / "cache"
seed = work / "seed.json"
cone = work / "cone.json"
session = work / "session"
source = Path("src/TargetScript.sml")
base = [binary, "--cache-dir", str(cache)]
common = [*base, "run-theory", "--holdir", holdir, "--target", "TargetTheory",
          "--event-fd", "1", "--session-checkpoints", str(session)]


def run_seed(node, *args, seed_path=seed, cone_path=cone, input_text=None, cache_dir=cache):
    command = [binary, "--cache-dir", str(cache_dir), *common[3:],
               "--incremental-seed", str(seed_path), "--cone-parents", str(cone_path),
               "--control-fd", "0", *args]
    if input_text is None:
        input_text = json.dumps({"type": "admit_run", "input_key": node["input_key"]}) + "\n"
    result = subprocess.run(command, input=input_text, text=True, capture_output=True,
                            timeout=60, cwd=minimal)
    return result.returncode, [json.loads(line) for line in result.stdout.splitlines()], result.stderr


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def plan(*flags):
    document = json.loads(subprocess.check_output([*base, "plan", "--json", *flags, "TargetTheory"]))
    return document["nodes"][-1]


def run_full(node, *args, expected=0):
    result = subprocess.run([*common, "--input-key", node["input_key"], *args],
                            capture_output=True, text=True, timeout=60)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert result.returncode == expected, (events, result.stderr)
    return events


original_text = source.read_text()
original = plan()
initial = run_full(original, "--write-seed", str(seed))
record = json.loads(seed.read_text())
metadata = list(Path(".holbuild").rglob("TargetScript.sml.key"))
assert len(metadata) == 1, metadata
metadata = metadata[0].read_text().splitlines()
assert f'deps_output_key={record["deps_output_key"]}' in metadata, metadata
assert record["dependency_context_key"] == next(event["heap_key"] for event in initial if event["type"] == "deps_loaded"), initial
assert record["base_sha"] == digest(source.read_text())
assert record["action"]["inputs"][0]["sha256"] == digest(Path("data/value").read_text())
assert record["library_self_lines"], record
output = initial[-1]
cone.write_text(json.dumps({
    "deps_output_key": record["deps_output_key"],
    "parents": {entry["name"]: entry["digest"] for entry in output["cutoff"]["dat_parents"]
                if entry["name"] in record["project_theories"]},
}))

edited_text = original_text.replace("Theorem last: T\nProof\n  slow (simp[])",
                                    "Theorem last: T\nProof\n  slow (ACCEPT_TAC TRUTH)")
assert edited_text != original_text
source.write_text(edited_text)
edited = plan()
minimal = work / "minimal"
for leaf in (source, Path("data/value")):
    dest = minimal / leaf
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(leaf.read_bytes())
code, events, log = run_seed(edited, input_text="")
assert code == 3 and [event["type"] for event in events] == ["keys", "abandoned"], (events, log)
assert events[0] == {"type": "keys", **{key: edited[key] for key in ("input_key", "self_key", "run_contract")}}, events
assert edited["input_key"] != original["input_key"] and edited["self_key"] != original["self_key"]
code, events, log = run_seed(edited, input_text='{"type":"cancel"}\n')
assert code == 3 and events[-1]["type"] == "abandoned" and not (minimal / ".holbuild").exists(), (events, log)

code, warm, log = run_seed(edited)
assert code == 0 and [event["type"] for event in warm] == ["keys", "deps_loaded", "verdict", "outputs"], (warm, log)
assert warm[2]["resume_kind"] == "context", warm
assert not list(minimal.rglob("ParentTheory.dat"))
manifest = cache / "actions" / edited["input_key"] / "manifest"
warm_manifest = manifest.read_bytes()
manifest.unlink()
edited_seed = work / "edited-seed.json"
full = run_full(edited, "--force=theory", "--write-seed", str(edited_seed))
edited_record = json.loads(edited_seed.read_text())
for field in ("deps_output_key", "dependency_context_key", "action_text", "self_action_text", "run_contract"):
    assert edited_record[field] == record[field], field
assert full[-1]["cutoff"]["dat_digest"] == output["cutoff"]["dat_digest"], full
assert full[-1]["cutoff"] == warm[-1]["cutoff"]
assert manifest.read_bytes() == warm_manifest

def fallback(node, reason, *args, **options):
    code, events, log = run_seed(node, *args, **options)
    assert code == 3 and events[-1]["type"] == "incremental_fallback", (events, log)
    assert events[-1]["reason"] == reason and not any(e["type"] == "verdict" for e in events), (events, log)


(minimal / "data/value").write_text("changed\n")
fallback(edited, "dependencies_changed")
(minimal / "data/value").write_bytes(Path("data/value").read_bytes())
(minimal / source).write_text(edited_text.replace("Ancestors Parent", "Ancestors Parent bool"))
fallback(edited, "dependencies_changed")
(minimal / source).write_text(edited_text + 'val _ = delayed_load ("noSuch" ^ "Lib") handle Fail _ => ();\n')
source.write_text((minimal / source).read_text())
missing = plan()
fallback(missing, "missing_load", "--edit-base-sha", digest(edited_text))
source.write_text(edited_text)
(minimal / source).write_text(edited_text)

wrong_cone = work / "wrong-cone.json"
cone_contents = json.loads(cone.read_text())
assert "Parent" in cone_contents["parents"], cone_contents
wrong_cone.write_text(json.dumps({**cone_contents, "parents": {"Parent": "0" * 40}}))
fallback(edited, "invalid_cone", "--edit-base-sha", digest(edited_text), cone_path=wrong_cone)

empty_cache = work / "empty"
empty_cache.mkdir()
(empty_cache / "hol-toolchains").symlink_to(cache / "hol-toolchains", target_is_directory=True)
fallback(edited, "missing_saved_state", "--session-checkpoints", str(work / "empty-session"),
         cache_dir=empty_cache)

index, = session.glob("checkpoint-store/checked-index.lease/*/current")
rows = index.read_text().splitlines()
family, = [row.removeprefix("family=") for row in rows if row.startswith("family=")]
latest = max((row.split() for row in rows if row.startswith("context ")), key=lambda row: int(row[3]))
saved = session / "checkpoint-store" / family / latest[5]
held = saved.with_suffix(".held")
saved.rename(held)
try:
    saved.write_bytes(b"invalid saved state")
    fallback(edited, "missing_saved_state", "--edit-base-sha", digest(edited_text))
finally:
    held.replace(saved)

project = Path("holproject.toml")
config = project.read_text()
project.write_text(config.replace("[build]\n", "[build]\ninstall_dependencies_first = true\n"))
install_seed = work / "install-seed.json"
run_full(plan(), "--write-seed", str(install_seed))
assert json.loads(install_seed.read_text())["install_dependencies_first"]
project.write_text(config)
fallback(edited, "dependencies_changed", seed_path=install_seed)

# Replay from a saved dependency heap so both sides of the edit execute.
for flags in [[], ["--probes-may-follow"]]:
    timed_seed = work / ("marked.json" if flags else "unmarked.json")
    timed_text = f"(* {timed_seed.stem} timing *)\n" + edited_text
    source.write_text(timed_text)
    run_full(plan(*flags), *flags, "--write-seed", str(timed_seed))
    first_changed = timed_text.index("slow (ACCEPT_TAC")
    for text, expected in [(timed_text, 0), (timed_text.replace("ACCEPT_TAC TRUTH", "NO_TAC"), 1)]:
        source.write_text(text)
        (minimal / source).write_text(text)
        node = plan(*flags)
        code, events, log = run_seed(node, *flags, "--edit-base-sha", "0" * 64,
                                     "--first-changed-byte", str(first_changed), seed_path=timed_seed)
        assert code == expected, (events, log)
        verdict, = [event for event in events if event["type"] == "verdict"]
        assert verdict["resume_kind"] == "deps" and verdict["ok"] == (expected == 0), verdict
        build_log, = (minimal / ".holbuild/logs/current").rglob("build.log")
        executions = [line.split("\t") for line in build_log.read_text().splitlines()
                      if line.startswith("holbuild proof-execution\t")]
        accepted = [row for row in executions if row[-1] in ("finished", "reported-failure")]
        assert {int(row[2]) > first_changed for row in accepted} == {False, True}, accepted
        expected_us = sum(int(end) - int(start) - int(excluded)
                          for _, _, last, start, end, excluded, _ in accepted if int(last) > first_changed)
        assert 0 < expected_us < verdict["proof_exec_us"] and verdict["required_steps_ms"] == expected_us // 1000, verdict
    source.write_text(edited_text)
    (minimal / source).write_text(edited_text)

failed_text = edited_text.replace("ACCEPT_TAC TRUTH", "NO_TAC")
source.write_text(failed_text)
(minimal / source).write_text(failed_text)
failed_node = plan()
code, events, log = run_seed(failed_node, "--edit-base-sha", digest(edited_text))
assert code == 1 and events[-1]["kind"] == "proof", (events, log)

passing_text = edited_text.replace("ACCEPT_TAC TRUTH", "TRY NO_TAC >> simp[]")
source.write_text(passing_text)
(minimal / source).write_text(passing_text)
passing = plan()
code, events, log = run_seed(passing, "--edit-base-sha", digest(failed_text))
assert code == 0 and events[-1]["type"] == "outputs", (events, log)
assert passing["self_key"] != failed_node["self_key"]

source.write_text(failed_text)
failure_seed = work / "failure-seed.json"
events = run_full(failed_node, "--write-seed", str(failure_seed), expected=1)
assert events[-1]["kind"] == "proof" and failure_seed.is_file(), events


# A parseable export with a wrong parent must fail publication even though HOL
# ran every declaration and reported the correct parents for the live theory.
corruptible = edited_text + r"""
val _ = Theory.export_theory ();
fun read name =
  let val input = TextIO.openIn name in TextIO.inputAll input before TextIO.closeIn input end;
fun substitute old replacement text =
  let val (prefix, rest) = Substring.position old (Substring.full text)
  in if Substring.isEmpty rest then raise Fail "target not found"
     else Substring.string prefix ^ replacement ^ Substring.string (Substring.triml (size old) rest)
  end;
val _ =
  if "intact" = "corrupt" then
    let
      val datPath = ".hol/objs/TargetTheory.dat"
      val smlPath = ".hol/objs/TargetTheory.sml"
      val dat = read datPath
      val corrupt = substitute (Theory.hash "Parent") (String.implode (List.tabulate (40, fn _ => #"0"))) dat
      val sml = substitute (HolbuildRuntime.sha1_string dat) (HolbuildRuntime.sha1_string corrupt) (read smlPath)
    in
      HolbuildRuntime.write_hol_file datPath corrupt;
      HolbuildRuntime.write_hol_file smlPath sml
    end
  else ();
"""
source.write_text(corruptible)
corruption_seed = work / "corruption-seed.json"
run_full(plan(), "--write-seed", str(corruption_seed))
corrupt_text = corruptible.replace('"intact"', '"corrupt"')
source.write_text(corrupt_text)
(minimal / source).write_text(corrupt_text)
corrupt_node = plan()
code, events, log = run_seed(corrupt_node, seed_path=corruption_seed)
assert code == 3 and [event["type"] for event in events] == ["keys", "deps_loaded", "verdict", "failed"], (events, log)
assert events[-2]["ok"] and events[-1]["kind"] == "publish" and "verified cone" in events[-1]["detail"], events

PY
