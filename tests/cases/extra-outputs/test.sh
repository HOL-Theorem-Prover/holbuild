#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

write_output_theory() {
  local project=$1 theory=$2 output=$3
  {
    cat <<SML
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["$output"]
SML
    cat
    cat <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "$theory";
val _ = export_theory();
SML
  } > "$project/src/${theory}Script.sml"
}

output_stamp() {
  python3 -c 'import os, sys; st = os.lstat(sys.argv[1]); print(st.st_ino, st.st_mtime_ns, st.st_ctime_ns)' "$1"
}

require_output_unchanged() {
  local operation=$1
  cmp "$expected" "$output"
  if [[ $(output_stamp "$output") != "$output_before" ]]; then
    echo "$operation replaced or modified the matching extra output" >&2
    exit 1
  fi
}

project=$tmpdir/project
write_simple_project "$project" extra-outputs
cat > "$project/src/AScript.sml" <<'SML'
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["results/A.nsv"]
val _ = let
  val out = TextIO.openOut "results/A.nsv"
in
  TextIO.output(out, "deterministic result\n");
  TextIO.closeOut out
end
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
Theorem a_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/build1.log" 2>&1
output=$project/src/results/A.nsv
require_file "$output"
require_grep "deterministic result" "$output"
metadata=$project/.holbuild/dep/extra-outputs/src/AScript.sml.key
require_grep "source_extra_output=results/A.nsv" "$metadata"

(cd "$project" && "$HOLBUILD_BIN" --verbose build ATheory) > "$tmpdir/build2.log" 2>&1
require_grep "ATheory is up to date" "$tmpdir/build2.log"

rm "$output"
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/restore.log" 2>&1
require_file "$output"
require_grep "deterministic result" "$output"
require_grep "restored from cache" "$tmpdir/restore.log"

expected=$tmpdir/expected.nsv
cp "$output" "$expected"
(cd "$project" && "$HOLBUILD_BIN" clean ATheory) > "$tmpdir/clean.log" 2>&1
require_no_file "$output"
cp "$expected" "$output"
touch -t 200001010000 "$output"
output_before=$(output_stamp "$output")
(cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" check ATheory) > "$tmpdir/check-restore.log" 2>&1
require_grep "cache hit: ATheory" "$tmpdir/check-restore.log"
require_output_unchanged "cache restore during check"
(cd "$project" && "$HOLBUILD_BIN" clean ATheory) > "$tmpdir/clean-after-check.log" 2>&1
require_no_file "$output"

cp "$expected" "$output"
output_before=$(output_stamp "$output")
(cd "$project" && "$HOLBUILD_BIN" build --force ATheory) > "$tmpdir/forced.log" 2>&1
require_grep "ATheory built" "$tmpdir/forced.log"
require_output_unchanged "local build"

blob_hash=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$expected")
blob=$HOLBUILD_CACHE/blobs/$blob_hash
for fault in corrupt missing; do
  require_file "$blob"
  rm "$metadata" "$blob"
  if [[ "$fault" == corrupt ]]; then
    printf 'corrupt\n' > "$blob"
  fi
  log=$tmpdir/$fault-blob.log
  (cd "$project" && HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" build ATheory) > "$log" 2>&1
  require_grep "cache miss: ATheory.*$blob_hash" "$log"
  require_grep "ATheory built" "$log"
  require_output_unchanged "rebuild after $fault cache blob"
done

for mode in restore local; do
  args=()
  result='restored from cache'
  if [[ "$mode" == local ]]; then
    args=(--force)
    result='built'
  fi
  for existing in different symlink; do
    log=$tmpdir/$mode-$existing.log
    (cd "$project" && "$HOLBUILD_BIN" clean ATheory) > "$log" 2>&1
    require_no_file "$output"
    if [[ "$existing" == different ]]; then
      printf 'different result\n' > "$output"
    else
      ln -s "$expected" "$output"
    fi
    (cd "$project" && "$HOLBUILD_BIN" build "${args[@]}" ATheory) >> "$log" 2>&1
    require_grep "ATheory $result" "$log"
    [[ ! -L "$output" ]] || { echo "$mode left the extra output as a symlink" >&2; exit 1; }
    cmp "$expected" "$output"
  done
done

archive=$tmpdir/extra-output.hbx
(cd "$project" && "$HOLBUILD_BIN" export -o "$archive" ATheory) > "$tmpdir/export.log" 2>&1
(cd "$project" && "$HOLBUILD_BIN" clean ATheory) > "$tmpdir/clean-before-import.log" 2>&1
import_cache=$tmpdir/import-cache
use_case_cache "$import_cache"
"$HOLBUILD_BIN" import "$archive" > "$tmpdir/import.log" 2>&1
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/restore-import.log" 2>&1
require_file "$output"
require_grep "deterministic result" "$output"
require_grep "restored from cache" "$tmpdir/restore-import.log"

python3 - "$project/src/AScript.sml" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
path.write_text(path.read_text().replace('results/A.nsv', 'results/B.nsv'))
PY
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/changed-output.log" 2>&1
new_output=$project/src/results/B.nsv
require_no_file "$output"
require_file "$new_output"

python3 - "$project/src/AScript.sml" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
text = text.replace('val _ = holbuild_extra_outputs ["results/B.nsv"]\n', '')
path.write_text(text)
PY
(cd "$project" && "$HOLBUILD_BIN" clean ATheory) > "$tmpdir/clean-removed-declaration.log" 2>&1
require_no_file "$new_output"

missing=$tmpdir/missing
write_simple_project "$missing" missing-extra-output
write_output_theory "$missing" A missing.nsv < /dev/null
if (cd "$missing" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/missing.log" 2>&1; then
  echo "action that omitted a declared extra output unexpectedly succeeded" >&2
  exit 1
fi
require_grep "did not produce declared extra output: missing.nsv" "$tmpdir/missing.log"

invalid=$tmpdir/invalid
write_simple_project "$invalid" invalid-extra-output
write_output_theory "$invalid" A ../outside.nsv < /dev/null
if (cd "$invalid" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/invalid.log" 2>&1; then
  echo "parent-relative extra output unexpectedly succeeded" >&2
  exit 1
fi
require_grep "must not contain . or .. components" "$tmpdir/invalid.log"

conflict=$tmpdir/conflict
write_simple_project "$conflict" conflicting-extra-outputs
for owner in A B; do
  write_output_theory "$conflict" "$owner" owned.nsv <<SML
val _ = let val out = TextIO.openOut "owned.nsv"
        in TextIO.output(out, "$owner\n"); TextIO.closeOut out end
SML
done
(cd "$conflict" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/owner-a.log" 2>&1
require_grep "A" "$conflict/src/owned.nsv"
if (cd "$conflict" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/owner-b-conflict.log" 2>&1; then
  echo "separately built extra-output owner unexpectedly replaced the first owner" >&2
  exit 1
fi
require_grep "extra output is already owned" "$tmpdir/owner-b-conflict.log"
require_grep "A" "$conflict/src/owned.nsv"
(cd "$conflict" && "$HOLBUILD_BIN" clean ATheory) > "$tmpdir/owner-a-clean.log" 2>&1
require_no_file "$conflict/src/owned.nsv"
(cd "$conflict" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/owner-b.log" 2>&1
require_grep "B" "$conflict/src/owned.nsv"

claim=$(find "$conflict/.holbuild/extra-outputs/owners" -type f -name '*.owner')
cp "$claim" "$tmpdir/owner-record"
printf 'corrupt\n' > "$claim"
if (cd "$conflict" && "$HOLBUILD_BIN" clean BTheory) > "$tmpdir/corrupt-owner.log" 2>&1; then
  echo "clean accepted a corrupt extra-output ownership record" >&2
  exit 1
fi
require_grep "invalid extra-output ownership record" "$tmpdir/corrupt-owner.log"
require_file "$conflict/src/owned.nsv"
cp "$tmpdir/owner-record" "$claim"

# Selected-plan conflicts are diagnosed before either action executes.
(cd "$conflict" && "$HOLBUILD_BIN" clean BTheory) > "$tmpdir/owner-b-clean.log" 2>&1
if (cd "$conflict" && "$HOLBUILD_BIN" build ATheory BTheory) > "$tmpdir/conflict.log" 2>&1; then
  echo "multiply-owned selected extra output unexpectedly succeeded" >&2
  exit 1
fi
require_grep "extra output has multiple owners" "$tmpdir/conflict.log"

(
  cd "$conflict"
  managed_holdir=$("$HOLBUILD_BIN" buildhol | tail -n 1)
  python3 - "$HOLBUILD_BIN" "$SCRIPT_DIR/../../lib/exec_action.sh" "$managed_holdir" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys

binary, lock_helpers, holdir = sys.argv[1:]
lock_path = Path(".holbuild/extra-outputs/registry.lock").resolve()
keys = {}
for theory in ("ATheory", "BTheory"):
    plan = json.loads(subprocess.check_output([binary, "plan", "--json", theory]))
    keys[theory] = next(node["input_key"] for node in plan["nodes"] if node["target"])
lock_path.parent.mkdir(parents=True, exist_ok=True)
children = []
try:
    with lock_path.open("a+") as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX)
        for theory, key in keys.items():
            command = [binary, "run-theory", "--holdir", holdir, "--target", theory, "--input-key", key, "--event-fd", "1"]
            trace = lock_path.with_name(f"{theory}.trace")
            if sys.platform == "linux":
                command = ["strace", "-f", "-qq", "-e", "trace=fcntl", "-P", str(lock_path),
                           "-o", str(trace), *command]
            child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                     start_new_session=True)
            children.append((theory, child))
            if sys.platform == "linux":
                subprocess.run(["bash", "-c", 'source "$1"; wait_for_exec_action_lock_conflict "$2" "$3"',
                                "bash", lock_helpers, str(trace), str(child.pid)], check=True, timeout=15)
    winners = []
    for theory, child in children:
        stdout, stderr = child.communicate(timeout=30)
        events = [json.loads(line) for line in stdout.splitlines()]
        if child.returncode == 0:
            assert events[-1]["type"] == "outputs", events
            winners.append(theory)
        else:
            assert child.returncode == 3, (child.returncode, events, stderr)
            assert "extra output is already owned" in events[-1]["detail"], events
    assert len(winners) == 1, winners
    assert Path("src/owned.nsv").read_text() == winners[0].removesuffix("Theory") + "\n"
    subprocess.run([binary, "clean", winners[0]], check=True)
finally:
    for _, child in children:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            child.wait(timeout=10)
PY
)

# A different script can take over a deleted theory's output. Switching back
# must restore the returning theory's contents, even with its artifacts present.
(cd "$conflict" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/takeover-a.log" 2>&1
mv "$conflict/src/AScript.sml" "$tmpdir/AScript.sml"
if ! (cd "$conflict" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/takeover-b.log" 2>&1; then
  cat "$tmpdir/takeover-b.log" >&2
  exit 1
fi
require_grep "^B$" "$conflict/src/owned.nsv"
mv "$conflict/src/BScript.sml" "$tmpdir/BScript.sml"
cp "$tmpdir/AScript.sml" "$conflict/src/AScript.sml"
(cd "$conflict" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/takeover-a-again.log" 2>&1
require_grep "^A$" "$conflict/src/owned.nsv"

# Claim the output while A still has its old record but no longer declares it.
printf 'Theory A\n' > "$conflict/src/AScript.sml"
cp "$tmpdir/BScript.sml" "$conflict/src/BScript.sml"
(cd "$conflict" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/takeover-removed-declaration.log" 2>&1
require_grep "^B$" "$conflict/src/owned.nsv"
(cd "$conflict" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/former-owner-rebuild.log" 2>&1
require_grep "^B$" "$conflict/src/owned.nsv"

mv "$tmpdir/AScript.sml" "$conflict/src/AScript.sml"
printf 'Theory B\nval _ = holbuild_extra_deps [variable]\n' > "$conflict/src/BScript.sml"
if ! (cd "$conflict" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/takeover-malformed-owner.log" 2>&1; then
  cat "$tmpdir/takeover-malformed-owner.log" >&2
  exit 1
fi
require_grep "^A$" "$conflict/src/owned.nsv"

# An unavailable generated script is still a project member.
mv "$tmpdir/BScript.sml" "$conflict/src/BScript.sml"
mv "$conflict/src/AScript.sml" "$conflict/AScript.sml.in"
cat >> "$conflict/holproject.toml" <<'TOML'

[[generate]]
name = "owner-script"
command = ["cp", "AScript.sml.in", "src/AScript.sml"]
inputs = ["AScript.sml.in"]
outputs = ["src/AScript.sml"]
TOML
if (cd "$conflict" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/takeover-missing-generated-owner.log" 2>&1; then
  echo "takeover accepted an unreadable owner in the project" >&2
  exit 1
fi
require_grep "could not read .*src/AScript.sml" "$tmpdir/takeover-missing-generated-owner.log"
require_grep "^A$" "$conflict/src/owned.nsv"
require_grep "ATheory" "$claim"

# A theory can write an SML source as an extra output, as EmitML code does. In
# a fresh checkout the source does not exist when the build is planned, so the
# theory that writes it must run before its users are planned.
generated=$tmpdir/generated-source
write_simple_project "$generated" generated-source
cat >> "$generated/holproject.toml" <<TOML

[actions.UseLib]
deps = ["GenTheory"]

[[executable]]
name = "useit"
output = "useit.exe"
objects = ["useit"]
TOML
cat > "$generated/src/GenScript.sml" <<SML
Theory Gen

fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["GenML.sml"];
val () = let val out = TextIO.openOut "GenML.sml"
         in TextIO.output (out, "structure GenML = struct val x = 42 end\n"); TextIO.closeOut out end;
SML
cat > "$generated/src/UseLib.sml" <<SML
structure UseLib = struct val y = GenML.x + 1 end
SML
cat > "$generated/src/useit.sml" <<SML
fun main () = print ("useit " ^ Int.toString UseLib.y ^ "\n")
SML
(cd "$generated" && "$HOLBUILD_BIN" build UseLib) > "$tmpdir/generated-build.log" 2>&1
require_file "$generated/.holbuild/obj/src/GenML.uo"
(cd "$generated" && "$HOLBUILD_BIN" clean GenTheory) > "$tmpdir/generated-clean.log" 2>&1
require_no_file "$generated/src/GenML.sml"
(cd "$generated" && "$HOLBUILD_BIN" executable useit) > "$tmpdir/generated-executable.log" 2>&1
"$generated/useit.exe" > "$tmpdir/generated-run.out"
require_grep "useit 43" "$tmpdir/generated-run.out"
