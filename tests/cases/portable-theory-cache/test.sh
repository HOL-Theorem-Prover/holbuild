#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
# shellcheck source=../../lib.sh
source "$HOLBUILD_ROOT/tests/lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$HOLBUILD_ROOT/tests/lib/exec_action.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

first=$tmpdir/first
second=$tmpdir/longer/second-checkout
write_simple_project "$first" portable
write_action_theorem "$first" A bool a_thm 'ACCEPT_TAC TRUTH'
write_action_theorem "$first" B A b_thm 'ACCEPT_TAC a_thm'
mkdir -p "$(dirname "$second")"
cp -R "$first" "$second"

build() {
  (cd "$1" && "$HOLBUILD_BIN" build BTheory) > "$2" 2>&1 ||
    { cat "$2" >&2; exit 1; }
}
build "$first" "$tmpdir/build.log"
build "$second" "$tmpdir/restore.log"
for theory in A B; do
  require_grep "${theory}Theory built" "$tmpdir/build.log"
  require_grep "${theory}Theory restored from cache" "$tmpdir/restore.log"
  for field in input_key deps_output_key dependency_context_key; do
    pattern="^$field=[a-f0-9]{64}$"
    a=$(grep -E "$pattern" "$first/.holbuild/dep/portable/src/${theory}Script.sml.key")
    b=$(grep -E "$pattern" "$second/.holbuild/dep/portable/src/${theory}Script.sml.key")
    [[ $a == "$b" ]] || { echo "$theory differs across roots: $a vs $b" >&2; exit 1; }
  done
done

# The restored loader files should work when HOL actually loads B from
# the second checkout. An existing exact cache hit would skip that load.
write_action_theorem "$second" C B c_thm 'ACCEPT_TAC b_thm'
(cd "$second" && "$HOLBUILD_BIN" build CTheory) > "$tmpdir/load.log" 2>&1 ||
  { cat "$tmpdir/load.log" >&2; exit 1; }
require_grep 'CTheory built' "$tmpdir/load.log"

# Build next to the uncheated cache entries. The statement of B is unchanged
# but its theorem now inherits the cheat through A.
write_action_theorem "$first" A bool a_thm cheat
build "$first" "$tmpdir/cheat.log"
require_grep 'BTheory built' "$tmpdir/cheat.log"

python3 - "$HOLBUILD_CACHE" "$first" "$second" <<'PY'
from hashlib import sha256
import json
from pathlib import Path
import re
import sys

cache, cheated, original = map(Path, sys.argv[1:])

def read_sidecar(root, name):
    stem = root / ".holbuild" / "obj" / "src" / f"{name}Theory"
    key = root / ".holbuild" / "dep" / "portable" / "src" / f"{name}Script.sml.key"
    input_key, = re.findall(r"^input_key=([a-f0-9]{64})$", key.read_text(), re.M)
    action = cache / "actions" / input_key
    manifest = (action / "manifest").read_bytes()
    cutoff_line, = (action / "cutoff").read_text().splitlines()
    cutoff = json.loads(cutoff_line)
    assert set(cutoff) == {"v", "manifest_sha256", "dat_digest", "sig_sha256", "sml_sha256", "dat_parents"}
    assert type(cutoff["v"]) is int and cutoff["v"] == 1
    assert cutoff["manifest_sha256"] == sha256(manifest).hexdigest()
    hashes = {suffix: sha256(stem.with_suffix(f".{suffix}").read_bytes()).hexdigest()
              for suffix in ("sig", "sml", "dat")}
    assert cutoff["sig_sha256"] == hashes["sig"]
    assert cutoff["sml_sha256"] == hashes["sml"]
    dat_digest, = re.findall(r'hash =\s*"([a-f0-9]{40})"', stem.with_suffix(".sml").read_text())
    assert cutoff["dat_digest"] == dat_digest
    dat_header, _, _ = stem.with_suffix(".dat").read_text().partition("(core-data")
    parents = re.findall(r'\("([^"]+)"\s*\.\s*"([a-f0-9]*)"\)', dat_header)
    assert cutoff["dat_parents"] == [{"name": parent, "digest": digest} for parent, digest in parents]
    return input_key, manifest, hashes, cutoff

old_a = read_sidecar(original, "A")[3]
key, manifest, hashes, old_b = read_sidecar(original, "B")
new_a = read_sidecar(cheated, "A")[3]
new_b = read_sidecar(cheated, "B")[3]
for child, parent in [(old_b, old_a), (new_b, new_a)]:
    assert {"name": "A", "digest": parent["dat_digest"]} in child["dat_parents"]
assert old_a["dat_digest"] != new_a["dat_digest"]
assert old_b["dat_digest"] != new_b["dat_digest"]

# The v4 record contains exactly the established rows. B's single project
# load is A and the default proof timeout is 2.5s.
expected = (f"holbuild-cache-action-v4\ninput_key={key}\nkind=theory\n"
            "proof-timeout=2.5\nload-metadata-v1\nparent A\n"
            f"blob sig {hashes['sig']}\nblob sml {hashes['sml']}\nblob dat {hashes['dat']}\n")
assert manifest == expected.encode(), manifest
PY

# Run a worker in each cache root against the same shared remote entries.
# Editing only a comment in A gives B a new input key with the same output
# dependency key. A worker in the other root can find B's prior cutoff entry.
remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server"
project=$tmpdir/worker-client
write_simple_project "$project" portable
cp "$second/src/"{A,B}Script.sml "$project/src/"
exec_action_client action-spec --upload BTheory > "$tmpdir/original.specs"
old_a_spec=$(action_field "$tmpdir/original.specs" portable:ATheory 4)
old_b_spec=$(action_field "$tmpdir/original.specs" portable:BTheory 4)
runtime=$("$HOLBUILD_BIN" --version --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["runtime"])')
require_grep "^holbuild-runtime=$runtime$" "$project/.holbuild/action-specs/$old_a_spec"
run_exec_action_in_worker_dir original-a "$old_a_spec"
expect_exec_action original-a 0 "status=built"
worker_cache=$tmpdir/worker-original-a
run_exec_action_worker original-b "$worker_cache" "$old_b_spec" "$tmpdir/cwd-original-a"
expect_exec_action original-b 0 "status=built"

printf '\n(* Same dependency outputs. *)\n' >> "$project/src/AScript.sml"
exec_action_client action-spec --upload BTheory > "$tmpdir/edited.specs"
new_a_spec=$(action_field "$tmpdir/edited.specs" portable:ATheory 4)
new_b_spec=$(action_field "$tmpdir/edited.specs" portable:BTheory 4)
run_exec_action_in_worker_dir edited-a "$new_a_spec"
expect_exec_action edited-a 0 "status=built"
run_exec_action_worker edited-b "$tmpdir/worker-edited-a" "$new_b_spec" "$tmpdir/cwd-edited-a"
expect_exec_action edited-b 0 "status=cached"
require_grep 'early cutoff: portable:BTheory reuses the build' "$tmpdir/edited-b.log"

# A digest-correct v4 entry with an old absolute .dat load path is a miss.
python3 - "$HOLBUILD_CACHE" "$second" <<'PYCODE'
from hashlib import sha256
from pathlib import Path
import re
import sys

cache, project = map(Path, sys.argv[1:])
metadata = project / ".holbuild/dep/portable/src/AScript.sml.key"
key, = re.findall(r"^input_key=([a-f0-9]{64})$", metadata.read_text(), re.M)
entry = cache / "actions" / key / "manifest"
manifest = entry.read_text()
digest, = re.findall(r"^blob sml ([a-f0-9]{64})$", manifest, re.M)
source = (cache / "blobs" / digest).read_bytes()
old = b'OS.Path.base (#(FILE)) ^ ".dat"'
assert source.count(old) == 1
source = source.replace(old, b'"/former-checkout/ATheory.dat"')
legacy_digest = sha256(source).hexdigest()
(cache / "blobs" / legacy_digest).write_bytes(source)
entry.write_text(manifest.replace(f"blob sml {digest}\n", f"blob sml {legacy_digest}\n"))
PYCODE

fallback=$tmpdir/fallback
mkdir -p "$fallback"
cp -R "$project/holproject.toml" "$second/src" "$fallback/"
build "$fallback" "$tmpdir/fallback.log"
require_grep 'Theory.sml names a fixed .dat path' "$tmpdir/fallback.log"
require_grep 'ATheory built' "$tmpdir/fallback.log"
cmp "$fallback/.holbuild/obj/src/ATheory.sml" "$second/.holbuild/obj/src/ATheory.sml"
