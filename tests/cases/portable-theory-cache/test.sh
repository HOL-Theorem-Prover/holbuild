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
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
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
theory_key() {
  sed -n 's/^input_key=//p' "$1/.holbuild/dep/$2/src/$3Script.sml.key"
}

same_keys() {
  local left=$1 right=$2 package=$3 theory=$4 field pattern a b
  for field in input_key deps_output_key dependency_context_key; do
    pattern="^$field=[a-f0-9]{64}$"
    a=$(grep -E "$pattern" "$left/.holbuild/dep/$package/src/${theory}Script.sml.key")
    b=$(grep -E "$pattern" "$right/.holbuild/dep/$package/src/${theory}Script.sml.key")
    [[ $a == "$b" ]] || { echo "$theory differs across roots: $a vs $b" >&2; exit 1; }
  done
}

build "$first" "$tmpdir/build.log"
build "$second" "$tmpdir/restore.log"
for theory in A B; do
  require_grep "${theory}Theory built" "$tmpdir/build.log"
  require_grep "${theory}Theory restored from cache" "$tmpdir/restore.log"
  same_keys "$first" "$second" portable "$theory"
done

# Separate builds keep the library's source outside the artifact root.
split_sources=$tmpdir/split-sources
split_copy=$tmpdir/longer/split-sources-copy
write_simple_project "$split_sources" split
write_action_theorem "$split_sources" Helper bool helper_thm 'ACCEPT_TAC TRUTH'
cat > "$split_sources/src/Support.sig" <<'SML'
signature Support = sig val thm : Thm.thm end
SML
cat > "$split_sources/src/Support.sml" <<'SML'
structure Support :> Support =
struct
  val thm = HelperTheory.helper_thm
end
SML
cat > "$split_sources/src/SplitScript.sml" <<'SML'
Theory Split
Ancestors bool
Libs Support

Theorem split_thm:
  T
Proof
  ACCEPT_TAC Support.thm
QED
SML
cp -R "$split_sources" "$split_copy"
split_first=$tmpdir/split-first
split_second=$tmpdir/longer/split-second
mkdir -p "$split_first" "$split_second"
(cd "$split_first" && "$HOLBUILD_BIN" --source-dir "$split_sources" build SplitTheory) > "$tmpdir/split-build.log" 2>&1 ||
  { cat "$tmpdir/split-build.log" >&2; exit 1; }
(cd "$split_second" && "$HOLBUILD_BIN" --source-dir "$split_copy" build SplitTheory) > "$tmpdir/split-restore.log" 2>&1 ||
  { cat "$tmpdir/split-restore.log" >&2; exit 1; }
require_grep 'SplitTheory built' "$tmpdir/split-build.log"
require_grep 'SplitTheory restored from cache' "$tmpdir/split-restore.log"
same_keys "$split_first" "$split_second" split Split

split_nested=$tmpdir/split-nested
mkdir -p "$split_nested"
cp -R "$split_sources" "$split_nested/sources"
(cd "$split_nested" && "$HOLBUILD_BIN" --source-dir sources build SplitTheory) > "$tmpdir/split-nested.log" 2>&1 ||
  { cat "$tmpdir/split-nested.log" >&2; exit 1; }
require_grep 'SplitTheory restored from cache' "$tmpdir/split-nested.log"
same_keys "$split_first" "$split_nested" split Split

split_moved=$tmpdir/longer/split-moved
mv "$split_first" "$split_moved"
printf 'val _ = print "SPLIT_CHECKPOINT_OK\\n";\n' > "$tmpdir/split.sml"
(cd "$split_moved" && "$HOLBUILD_BIN" --source-dir "$split_sources" run --from SplitTheory "$tmpdir/split.sml") \
  > "$tmpdir/split-moved.log" 2>&1 || { cat "$tmpdir/split-moved.log" >&2; exit 1; }
require_grep 'starting from its deps_loaded checkpoint' "$tmpdir/split-moved.log"
require_grep 'SPLIT_CHECKPOINT_OK' "$tmpdir/split-moved.log"

mv "$split_moved/.holbuild" "$split_sources/"
(cd "$split_sources" && "$HOLBUILD_BIN" run --from SplitTheory "$tmpdir/split.sml") \
  > "$tmpdir/split-joined.log" 2>&1 || { cat "$tmpdir/split-joined.log" >&2; exit 1; }
require_grep 'starting from its deps_loaded checkpoint' "$tmpdir/split-joined.log"
require_grep 'SPLIT_CHECKPOINT_OK' "$tmpdir/split-joined.log"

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
control=$tmpdir/control
start_remote_cache_server "$remote_root" "$tmpdir/server" "$control"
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

check_alias() {
  python3 - "$1/actions/$2" "$1/actions/$3" <<'PYCODE'
from hashlib import sha256
import json
from pathlib import Path
import sys

old, new = map(Path, sys.argv[1:])
assert old != new
old_manifest = (old / "manifest").read_bytes()
new_manifest = (new / "manifest").read_bytes()
assert new_manifest == old_manifest.replace(
    f"input_key={old.name}\n".encode(), f"input_key={new.name}\n".encode()
)
old_cutoff = json.loads((old / "cutoff").read_text())
new_cutoff = json.loads((new / "cutoff").read_text())
assert old_cutoff.pop("manifest_sha256") == sha256(old_manifest).hexdigest()
assert new_cutoff.pop("manifest_sha256") == sha256(new_manifest).hexdigest()
assert old_cutoff == new_cutoff
PYCODE
}

# This worker still has the original sidecar when it publishes a new alias.
printf '\n(* One more output-neutral edit. *)\n' >> "$project/src/AScript.sml"
exec_action_client action-spec --upload BTheory > "$tmpdir/warm.specs"
warm_a_spec=$(action_field "$tmpdir/warm.specs" portable:ATheory 4)
warm_b_spec=$(action_field "$tmpdir/warm.specs" portable:BTheory 4)
run_exec_action_worker warm-a "$worker_cache" "$warm_a_spec" "$tmpdir/cwd-original-a"
expect_exec_action warm-a 0 "status=built"
run_exec_action_worker warm-b "$worker_cache" "$warm_b_spec" "$tmpdir/cwd-original-a"
expect_exec_action warm-b 0 "status=cached"
require_grep 'early cutoff: portable:BTheory reuses the build' "$tmpdir/warm-b.log"
old_b_key=$(action_field "$tmpdir/original.specs" portable:BTheory 2)
warm_b_key=$(action_field "$tmpdir/warm.specs" portable:BTheory 2)
check_alias "$worker_cache" "$old_b_key" "$warm_b_key"

# Keep the entry and its blobs valid apart from the generated data load.
write_fixed_dat_path() {
  python3 "$HOLBUILD_ROOT/tests/fixtures/rewrite_cached_dat_load.py" "$1" "$2" '"/former-checkout/ATheory.dat"'
}

old_a_key=$(action_field "$tmpdir/original.specs" portable:ATheory 2)
remote_a_key=$(exec_action_cache_key "$old_a_key")
remote_a=$remote_root/ac/$remote_a_key
cp "$remote_a" "$tmpdir/portable-remote-a"
write_fixed_dat_path "$worker_cache" "$old_a_key"
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" \
  "$worker_cache" "$old_a_key" "$remote_root/cas" "$remote_a"
cp "$remote_a" "$control/ac-stale-$remote_a_key"
touch "$control/ac-stale-keep-$remote_a_key"
run_exec_action_in_worker_dir repaired-a "$old_a_spec"
expect_exec_action repaired-a 0 "status=built"
require_grep 'Theory.sml names a fixed .dat path' "$tmpdir/repaired-a.log"
cmp "$tmpdir/portable-remote-a" "$remote_a"

# The proxy still serves the nonportable entry. B must recover when it
# reaches A as a dependency, even though the normal GET returns stale data.
remote_b_key=$(exec_action_cache_key "$old_b_key")
remote_b=$remote_root/ac/$remote_b_key
rm "$remote_b"
run_exec_action_in_worker_dir restored-b "$old_b_spec"
expect_exec_action restored-b 0 "status=built"

cp "$second/src/AScript.sml" "$project/src/AScript.sml"
exec_action_client action-spec --upload --check-only BTheory > "$tmpdir/light.specs"
light_b_spec=$(action_field "$tmpdir/light.specs" portable:BTheory 4)
: > "$control/no-cache-gets"
run_exec_action_in_worker_dir light-b "$light_b_spec"
expect_exec_action light-b 0 "status=cached"
exec_action_phases light-b | grep -qx 'hydlightn:1'
require_grep "^$remote_a_key$" "$control/no-cache-gets"

local_a_key=$(theory_key "$second" portable A)
local_a=$HOLBUILD_CACHE/actions/$local_a_key/manifest
cp "$local_a" "$tmpdir/portable-local-a"
proxy_checkout=$tmpdir/proxy-checkout
mkdir -p "$proxy_checkout"
cp -R "$project/holproject.toml" "$second/src" "$proxy_checkout/"
write_fixed_dat_path "$HOLBUILD_CACHE" "$local_a_key"
(cd "$proxy_checkout" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build ATheory) \
  > "$tmpdir/proxy-local.log" 2>&1 || { cat "$tmpdir/proxy-local.log" >&2; exit 1; }
require_grep 'ATheory restored from .*cache' "$tmpdir/proxy-local.log"
cmp "$tmpdir/portable-local-a" "$local_a"

# An ordinary GET can also disagree with a successful publication when the
# proxy's old SML is portable. A forced worker must confirm before dropping.
exec_action_client action-spec --upload --force=theory ATheory > "$tmpdir/forced.specs"
forced_a_spec=$(action_field "$tmpdir/forced.specs" portable:ATheory 4)
python3 "$HOLBUILD_ROOT/tests/fixtures/rewrite_cached_dat_load.py" "$tmpdir/worker-repaired-a" "$old_a_key" \
  'OS.Path.base (#(FILE)) ^ ".dat" (* alternate portable output *)'
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" \
  "$tmpdir/worker-repaired-a" "$old_a_key" "$remote_root/cas" "$control/ac-stale-$remote_a_key"
run_exec_action_in_worker_dir verified-forced-a "$forced_a_spec"
expect_exec_action verified-forced-a 0 "status=built"
cmp "$tmpdir/portable-remote-a" "$remote_a"
rm "$control/ac-stale-$remote_a_key" "$control/ac-stale-keep-$remote_a_key"
run_exec_action_in_worker_dir restored-a "$old_a_spec"
expect_exec_action restored-a 0 "status=cached"

# A stale observation of B can record the wrong A digest while the origin
# has valid B outputs. A forced B conflicts with different portable SML.
b_cache=$tmpdir/worker-restored-b
cp "$b_cache/actions/$old_b_key/manifest" "$tmpdir/portable-local-b"
python3 - "$b_cache" "$old_b_key" <<'PYCODE'
from hashlib import sha256
from pathlib import Path
import re
import sys

cache, key = Path(sys.argv[1]), sys.argv[2]
entry = cache / "actions" / key / "manifest"
manifest = entry.read_text()
digest, = re.findall(r"^blob dat ([a-f0-9]{64})$", manifest, re.M)
data = (cache / "blobs" / digest).read_bytes()
data, count = re.subn(rb'(\("A"\s*\.\s*")[a-f0-9]{40}', rb'\g<1>' + b"0" * 40, data)
assert count == 1
new_digest = sha256(data).hexdigest()
(cache / "blobs" / new_digest).write_bytes(data)
entry.write_text(manifest.replace(f"blob dat {digest}\n", f"blob dat {new_digest}\n"))
PYCODE
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" \
  "$b_cache" "$old_b_key" "$remote_root/cas" "$control/ac-stale-$remote_b_key"
touch "$control/ac-stale-keep-$remote_b_key"
cp "$tmpdir/portable-local-b" "$b_cache/actions/$old_b_key/manifest"
python3 "$HOLBUILD_ROOT/tests/fixtures/rewrite_cached_dat_load.py" "$b_cache" "$old_b_key" \
  'OS.Path.base (#(FILE)) ^ ".dat" (* different portable B output *)'
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" \
  "$b_cache" "$old_b_key" "$remote_root/cas" "$remote_b"
cp "$remote_b" "$tmpdir/portable-remote-b"
exec_action_client action-spec --upload --force=theory BTheory > "$tmpdir/forced-child.specs"
forced_b_spec=$(action_field "$tmpdir/forced-child.specs" portable:BTheory 4)
: > "$request_log"
run_exec_action_in_worker_dir conflicting-forced-b "$forced_b_spec"
expect_exec_action conflicting-forced-b 3 "status=failed" "failure=publish"
require_grep 'the remote cache holds different outputs' "$tmpdir/conflicting-forced-b.log"
require_no_grep "^PUT /ac/$remote_b_key$" "$request_log"
cmp "$tmpdir/portable-remote-b" "$remote_b"
rm "$control/ac-stale-$remote_b_key" "$control/ac-stale-keep-$remote_b_key"

# A normal local restore rejects the entry and replaces it.
write_fixed_dat_path "$HOLBUILD_CACHE" "$local_a_key"

fallback=$tmpdir/fallback
mkdir -p "$fallback"
cp -R "$project/holproject.toml" "$second/src" "$fallback/"
build "$fallback" "$tmpdir/fallback.log"
require_grep 'Theory.sml names a fixed .dat path' "$tmpdir/fallback.log"
require_grep 'ATheory built' "$tmpdir/fallback.log"
cmp "$fallback/.holbuild/obj/src/ATheory.sml" "$second/.holbuild/obj/src/ATheory.sml"
cmp "$tmpdir/portable-local-a" "$local_a"

# A forced build reaches publication without first trying cache restore.
write_fixed_dat_path "$HOLBUILD_CACHE" "$local_a_key"
(cd "$fallback" && "$HOLBUILD_BIN" build --force ATheory) > "$tmpdir/force.log" 2>&1 ||
  { cat "$tmpdir/force.log" >&2; exit 1; }
require_grep 'ATheory built' "$tmpdir/force.log"
cmp "$tmpdir/portable-local-a" "$local_a" || { cat "$tmpdir/force.log" >&2; exit 1; }

# A client exporting a run on this theory cannot seed the remote cache
# with a nonportable local entry.
write_fixed_dat_path "$HOLBUILD_CACHE" "$local_a_key"
rm "$remote_a"
: > "$request_log"
if exec_action_client run-action --export-only --script "$tmpdir/split.sml" \
    --output result portable:ATheory > "$tmpdir/export.log" 2>&1; then
  echo "client exported a run using nonportable Theory.sml" >&2
  exit 1
fi
require_grep 'could not publish portable:ATheory to the remote cache' "$tmpdir/export.log"
[[ ! -e "$remote_a" ]] || { echo "client uploaded nonportable Theory.sml" >&2; exit 1; }
require_no_grep '^PUT /cas/' "$request_log"
cp "$tmpdir/portable-local-a" "$local_a"

# The local build aliases B after an output-neutral dependency edit too.
local_old_key=$(theory_key "$second" portable B)
printf '\n(* Local output-neutral edit. *)\n' >> "$second/src/AScript.sml"
HOLBUILD_CACHE_TRACE=1 build "$second" "$tmpdir/local-alias.log"
require_grep 'early cutoff: BTheory ' "$tmpdir/local-alias.log"
local_new_key=$(theory_key "$second" portable B)
check_alias "$HOLBUILD_CACHE" "$local_old_key" "$local_new_key"
