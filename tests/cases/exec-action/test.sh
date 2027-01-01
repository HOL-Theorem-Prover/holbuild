#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# Export specs from one checkout, run them as a worker would with only the
# remote cache as input, then restore the results in the original checkout.

tmpdir=$(make_temp_dir)
background=()
cleanup() {
  cleanup_pids TERM ${background[@]+"${background[@]}"} "${server_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

remote_root=$tmpdir/remote
control=$tmpdir/control
start_remote_cache_server "$remote_root" "$tmpdir/server" "$control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" worker
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["results/A.nsv"]
val _ = let val out = TextIO.openOut "results/A.nsv"
        in TextIO.output (out, "A result\n"); TextIO.closeOut out end

Theorem a_thm:
  T
Proof
  simp[]
QED

Theorem a_thm2:
  T /\ T
Proof
  simp[]
QED
SML
cat > "$project/src/helperLib.sml" <<'SML'
structure helperLib = struct val helper_value = 1 end
SML
echo data > "$project/src/data.txt"
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A
Libs helperLib

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["data.txt"]

Theorem b_thm:
  T
Proof
  ACCEPT_TAC (CONJUNCT1 a_thm2)
QED
SML
write_action_theorem "$project" C B c_thm 'ACCEPT_TAC b_thm'
cat > "$project/src/MissingRssScript.sml" <<'SML'
Theory MissingRss
Ancestors bool

Theorem checked: T
Proof
  simp[]
QED

(* A directory at the report path makes the exporter fail to open it. *)
val _ = OS.FileSys.mkDir "holbuild-peak-rss.txt"
SML

worker() { run_exec_action_in_worker_dir "$@"; }

expect() {
  expect_exec_action "$1" "$2" holbuild-action-result-v1 ${3+"${@:3}"}
}

exec_action_client action-spec --upload --all-checkpoints CTheory MissingRssTheory > "$tmpdir/batch.txt"
spec_a=$(action_field "$tmpdir/batch.txt" worker:ATheory 4)
spec_b=$(action_field "$tmpdir/batch.txt" worker:BTheory 4)
spec_c=$(action_field "$tmpdir/batch.txt" worker:CTheory 4)
spec_missing_rss=$(action_field "$tmpdir/batch.txt" worker:MissingRssTheory 4)
key_a=$(action_field "$tmpdir/batch.txt" worker:ATheory 2)
[[ -n "$spec_a" && -n "$spec_b" && -n "$spec_c" && -n "$spec_missing_rss" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

# A theory whose parent isn't in the cache yet fails without building it.
worker early "$spec_c"
expect early 3 "spec=$spec_c" "status=failed" "failure=input-missing" "missing=theory $key_a"

# A spec that doesn't match its own action text is rejected, as is one the
# cache doesn't have.
python3 - "$project/.holbuild/action-specs/$spec_a" "$tmpdir/tampered" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data.replace(b"\naction-text\n", b"\naction-text\n(* edited *)\n", 1))
PY
spec_tampered=$(sha256sum "$tmpdir/tampered" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/tampered" "$remote_url/cas/$spec_tampered"
worker tampered "$spec_tampered"
expect tampered 4 "status=failed" "failure=spec-rejected"
require_grep '^detail=.' "$tmpdir/tampered.result"
if grep -q '^log=' "$tmpdir/tampered.result"; then
  echo 'a rejected spec uploaded a log' >&2
  exit 1
fi
# So is one whose extra input isn't the file its action text names.
python3 - "$project/.holbuild/action-specs/$spec_b" "$tmpdir/other-input" <<'PY'
import hashlib, sys
lines = open(sys.argv[1], "rb").read().split(b"\n")
other = hashlib.sha256(b"other data\n").hexdigest().encode()
for i, line in enumerate(lines):
    if line.startswith(b"file input "):
        fields = line.split(b" ")
        fields[3] = other
        lines[i] = b" ".join(fields)
        break
else:
    sys.exit("spec has no file input line")
open(sys.argv[2], "wb").write(b"\n".join(lines))
PY
spec_other=$(sha256sum "$tmpdir/other-input" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/other-input" "$remote_url/cas/$spec_other"
worker other-input "$spec_other"
expect other-input 4 "status=failed" "failure=spec-rejected"
# Or one with an extra output its action text doesn't declare.
python3 - "$project/.holbuild/action-specs/$spec_a" "$tmpdir/extra-output" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data.replace(b"\naction-text\n", b"\noutput extra extra.txt\naction-text\n", 1))
PY
spec_extra=$(sha256sum "$tmpdir/extra-output" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/extra-output" "$remote_url/cas/$spec_extra"
worker extra-output "$spec_extra"
expect extra-output 4 "status=failed" "failure=spec-rejected"
require_grep "the extra outputs do not match the action text" "$tmpdir/extra-output.log"
# Matching declarations and action hashes must not let the trusted parent
# publish files outside the validated stage tree.
echo 'outside-output-sentinel' > "$tmpdir/outside-output"
for output in "../../../../../../../../../../../../${tmpdir#/}/outside-output" \
              /proc/self/environ ../outside-output results/../../../outside-output ./..; do
  python3 - "$project/.holbuild/action-specs/$spec_a" "$tmpdir/escape-output" "$output" <<'PY'
import hashlib, sys
head, text = open(sys.argv[1], "rb").read().split(b"\naction-text\n", 1)
output = sys.argv[3].encode()
head += b"\noutput extra " + output
text += b"source_extra_output=" + output + b"\n"
key = hashlib.sha256(text).hexdigest().encode()
lines = []
for line in head.split(b"\n"):
    if line.startswith(b"input-key="): line = b"input-key=" + key
    elif line.startswith(b"action-text-sha256="): line = b"action-text-sha256=" + key
    lines.append(line)
open(sys.argv[2], "wb").write(b"\n".join(lines) + b"\naction-text\n" + text)
PY
  spec_escape_output=$(sha256sum "$tmpdir/escape-output" | cut -d' ' -f1)
  curl -fsS -X PUT --data-binary "@$tmpdir/escape-output" "$remote_url/cas/$spec_escape_output"
  worker escape-output "$spec_escape_output"
  expect escape-output 4 "status=failed" "failure=spec-rejected"
  require_grep "leaves the action root" "$tmpdir/escape-output.log"
done
# Or one whose package, though consistent with its action text, would put
# files outside the action root.
for package in ../../x ./..; do
  python3 - "$project/.holbuild/action-specs/$spec_a" "$tmpdir/escape" "$package" <<'PY'
import hashlib, sys
head, text = open(sys.argv[1], "rb").read().split(b"\naction-text\n", 1)
package = sys.argv[3].encode()
old = [l for l in head.split(b"\n") if l.startswith(b"target ")][0].split(b" ")[1].split(b":")[0]
text = text.replace(b"\npackage=" + old + b"\n", b"\npackage=" + package + b"\n", 1)
key = hashlib.sha256(text).hexdigest().encode()
lines = []
for line in head.split(b"\n"):
    if line.startswith(b"input-key="): line = b"input-key=" + key
    elif line.startswith(b"action-text-sha256="): line = b"action-text-sha256=" + key
    elif line.startswith(b"target "): line = line.replace(old + b":", package + b":", 1)
    elif line.startswith(b"source "): line = line.replace(b" " + old + b" ", b" " + package + b" ", 1)
    lines.append(line)
open(sys.argv[2], "wb").write(b"\n".join(lines) + b"\naction-text\n" + text)
PY
  spec_escape=$(sha256sum "$tmpdir/escape" | cut -d' ' -f1)
  curl -fsS -X PUT --data-binary "@$tmpdir/escape" "$remote_url/cas/$spec_escape"
  worker escape "$spec_escape"
  expect escape 4 "status=failed" "failure=spec-rejected"
  require_grep "path $package leaves the action root" "$tmpdir/escape.log"
done
# A file hash names a blob in the worker's cache, so a hash that is a path
# must be rejected before any lookup.
python3 - "$project/.holbuild/action-specs/$spec_a" "$tmpdir/blob-path" \
  "../../../../../../../../../../../../${tmpdir#/}/outside-output" <<'PY'
import sys
head, text = open(sys.argv[1], "rb").read().split(b"\naction-text\n", 1)
head += b"\nfile library lib/Outside.sml " + sys.argv[3].encode() + b" 24"
open(sys.argv[2], "wb").write(head + b"\naction-text\n" + text)
PY
spec_blob_path=$(sha256sum "$tmpdir/blob-path" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/blob-path" "$remote_url/cas/$spec_blob_path"
worker blob-path "$spec_blob_path"
expect blob-path 4 "status=failed" "failure=spec-rejected"
require_grep "a file's SHA-256 is malformed" "$tmpdir/blob-path.log"
# Or one that writes where the worker keeps a dependency other than as
# that dependency: a library manifest over its object, a library file or
# an output at its script, or a path spelled two ways.
for edit in manifest alias library output dot; do
  python3 - "$project/.holbuild/action-specs/$spec_b" "$tmpdir/overlap" "$edit" <<'PY'
import sys
head, text = open(sys.argv[1], "rb").read().split(b"\naction-text\n", 1)
lines = head.split(b"\n")
dep = [l for l in lines if l.startswith(b"dep theory ")][0].split(b" ")
target, stem = dep[2], dep[3]
edit = sys.argv[3]
if edit == "manifest":
    lines.append(b"lib " + target + b" " + stem + b" .ui")
elif edit == "alias":
    directory, name = stem.rsplit(b"/", 1)
    lines.append(b"lib " + target + b" " + directory + b"/.hol/objs/" + name + b" .ui")
elif edit == "library":
    lines.append(b"file library " + stem + b".sml " + b"0" * 64 + b" 24")
elif edit == "output":
    lines = [b"output sml " + stem + b".sml" if l.startswith(b"output sml ") else l for l in lines]
else:
    lines.append(b"file library .holbuild/action-src/./lib/A.sml " + b"0" * 64 + b" 24")
open(sys.argv[2], "wb").write(b"\n".join(lines) + b"\naction-text\n" + text)
PY
  spec_overlap=$(sha256sum "$tmpdir/overlap" | cut -d' ' -f1)
  curl -fsS -X PUT --data-binary "@$tmpdir/overlap" "$remote_url/cas/$spec_overlap"
  worker overlap "$spec_overlap"
  expect overlap 4 "status=failed" "failure=spec-rejected"
  case $edit in
    manifest|alias) require_grep "two items of the spec write" "$tmpdir/overlap.log" ;;
    library|dot) require_grep "a library file is not a canonical action-src path" "$tmpdir/overlap.log" ;;
    output) require_grep "the outputs are not one theory's" "$tmpdir/overlap.log" ;;
  esac
done
worker absent "$(printf 'absent' | sha256sum | cut -d' ' -f1)"
expect absent 4 "status=failed" "failure=spec-rejected"

# A worker hands over the spec it fetched (--spec-file): exec-action refuses
# one whose digest isn't the spec it runs, and takes the right one without
# fetching it again (the early run above fetched it).
worker handed-wrong "$spec_c" --spec-file "$tmpdir/tampered"
expect handed-wrong 4 "status=failed" "failure=spec-rejected"
require_grep "does not have digest $spec_c" "$tmpdir/handed-wrong.log"
fetched=$(grep -c "^GET /cas/$spec_c" "$request_log" || true)
[[ "$fetched" -gt 0 ]] || { echo "the early run fetched no spec" >&2; exit 1; }
worker handed "$spec_c" --spec-file "$project/.holbuild/action-specs/$spec_c"
expect handed 3 "spec=$spec_c" "status=failed" "failure=input-missing" "missing=theory $key_a"
[[ "$(grep -c "^GET /cas/$spec_c" "$request_log" || true)" == "$fetched" ]] || {
  echo "exec-action fetched the spec it was handed" >&2
  exit 1
}

# Two workers run the same spec at once: both succeed, and the cache holds
# one entry for it.
worker_bg() {
  ( worker "$@"; echo "$worker_status" > "$tmpdir/$1.status" ) &
  background+=("$!")
}
worker_bg twin1 "$spec_a"
worker_bg twin2 "$spec_a"
wait "${background[@]}"
background=()
for name in twin1 twin2; do
  worker_status=$(< "$tmpdir/$name.status")
  expect "$name" 0 "spec=$spec_a" "input-key=$key_a"
  grep -qx 'status=built\|status=cached' "$tmpdir/$name.result" || { cat "$tmpdir/$name.result" >&2; exit 1; }
done
built=$(grep -lx 'status=built' "$tmpdir/twin1.result" "$tmpdir/twin2.result" | head -n 1)
[[ -n "$built" ]] || { echo "neither concurrent worker built the action" >&2; exit 1; }
built_worker=$tmpdir/worker-$(basename "$built" .result)
ac_a=$(action_field "$tmpdir/batch.txt" worker:ATheory 3)
require_file "$remote_root/ac/$ac_a"

# Only the trees the hydrate keeps stay, with their records, for the next
# action; the writable trees and the action's own files go, so another
# tenant can't inherit them.
for dir in stage logs tool-cache ahead action-spec; do
  [[ ! -e "$built_worker/action/.holbuild/$dir" ]] || { echo "the action's $dir was not emptied" >&2; exit 1; }
done
require_file "$built_worker/action-resident"
[[ ! -e "$built_worker/checkpoints" ]] || { echo "the worker retained private checkpoints" >&2; exit 1; }

require_grep '^peak-rss-mb=[1-9][0-9]*$' "$built"
require_grep '^log=[0-9a-f]\{64\} [0-9][0-9]*$' "$built"
log_sha=$(result_log_hash "$built")
curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/a-build.log"
[[ -s "$tmpdir/a-build.log" ]] || { echo "the uploaded log is empty" >&2; exit 1; }

# A subdirectory theory still publishes when the exporter could not record RSS.
worker missing-rss "$spec_missing_rss"
expect missing-rss 0 "status=built"
if grep -q '^peak-rss-mb=' "$tmpdir/missing-rss.result"; then
  echo 'unwritable RSS report was reported as present' >&2
  exit 1
fi

# A script run without proof steps installs no proof runtime: its load,
# script and export are still timed, from the marks the stage prints, also
# after output the script leaves without a newline.
cat > "$project/src/PlainScript.sml" <<'SML'
Theory Plain
Ancestors bool

Theorem plain_thm:
  T
Proof
  simp[]
QED

val _ = TextIO.output (TextIO.stdErr, "no newline after this")
SML
exec_action_client action-spec --upload --skip-proof-steps PlainTheory > "$tmpdir/batch-plain.txt"
spec_plain=$(action_field "$tmpdir/batch-plain.txt" worker:PlainTheory 4)
worker plain "$spec_plain"
expect plain 0 "status=built"
for phase in holload holscript holexport; do
  grep -qE "^phase-ms=(.*,)?$phase:[0-9]+(,|\$)" "$tmpdir/plain.result" || {
    echo "the plain script's record lacks phase $phase:" >&2; cat "$tmpdir/plain.result" >&2; exit 1; }
done
if grep -qE '^phase-ms=(.*,)?(holtactics|holscriptstart|holscriptend|holexportend):' "$tmpdir/plain.result"; then
  echo "the plain script's record has a proof runtime phase or a raw mark:" >&2; cat "$tmpdir/plain.result" >&2; exit 1
fi

# Goal differences require the proof runtime at the spec boundary too.
awk '{print} /^option proof-steps=false$/ {print "option goal-differences=true"}' \
  "$project/.holbuild/action-specs/$spec_plain" > "$tmpdir/incompatible-goal-format"
spec_incompatible=$(sha256sum "$tmpdir/incompatible-goal-format" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/incompatible-goal-format" "$remote_url/cas/$spec_incompatible"
worker incompatible-goal-format "$spec_incompatible"
expect incompatible-goal-format 4 "status=failed" "failure=spec-rejected"
require_grep "goal-differences requires proof-steps" "$tmpdir/incompatible-goal-format.log"

: > "$request_log"
worker again "$spec_a"
expect again 0 "status=cached"
entry_blobs=$(sed -n 's/^blob [^ ]* \([0-9a-f]\{64\}\)$/\1/p' "$remote_root/ac/$ac_a")
[[ -n "$entry_blobs" ]]
for hash in $entry_blobs; do
  if grep -Fqx -e "HEAD /cas/$hash" -e "PUT /cas/$hash" "$request_log"; then
    echo "a cached action probed or re-uploaded its output $hash" >&2
    exit 1
  fi
done

# The host still serves a blob that expired at the origin. A rebuild of
# the same outputs has to put it back before reporting success.
exec_action_client action-spec --upload --all-checkpoints --force=theory ATheory > "$tmpdir/batch-force-a.txt"
spec_forced_a=$(action_field "$tmpdir/batch-force-a.txt" worker:ATheory 4)
[[ "$(action_field "$tmpdir/batch-force-a.txt" worker:ATheory 2)" == "$key_a" ]]
sig_a=$(awk '$1 == "blob" && $2 == "sig" { print $3 }' "$remote_root/ac/$ac_a")
cp "$remote_root/ac/$ac_a" "$tmpdir/before-force-a"
mv "$remote_root/cas/$sig_a" "$control/cas-cached-$sig_a"
curl -fsS "$remote_url/cas/$sig_a" > "$tmpdir/host-sig-a"
# During an origin error the host can still answer HEAD and GET from disk.
echo 200 > "$control/cas-head-status-$sig_a"
echo 503 > "$control/cas-put-status-$sig_a"
HOLBUILD_TEST_CACHE_RETRY_DELAYS= worker forced-a-failed "$spec_forced_a"
expect forced-a-failed 3 "status=failed" "failure=unavailable"
[[ ! -e "$remote_root/cas/$sig_a" ]]
rm "$control/cas-head-status-$sig_a" "$control/cas-put-status-$sig_a"
: > "$request_log"
worker forced-a "$spec_forced_a"
expect forced-a 0 "status=built"
cmp "$built_worker/actions/$key_a/manifest" "$tmpdir/worker-forced-a/actions/$key_a/manifest"
cmp "$tmpdir/before-force-a" "$remote_root/ac/$ac_a"
require_grep "^PUT /cas/$sig_a$" "$request_log"
cmp "$tmpdir/host-sig-a" "$remote_root/cas/$sig_a"
rm "$control/cas-cached-$sig_a"

# A truncated remote header is an input miss for its children. The owner
# rebuilds and replaces the bad entry so a second worker gets a cache hit.
truncate_cached_theory_header "$tmpdir/worker-again" "$key_a"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
  "$tmpdir/worker-again" "$key_a" "$remote_root/cas" "$remote_root/ac/$ac_a"
cp "$remote_root/ac/$ac_a" "$tmpdir/bad-entry"
worker bad-parent "$spec_b"
expect bad-parent 3 "failure=input-missing" "missing=theory $key_a"
require_grep 'invalid theory parent header' "$tmpdir/bad-parent.result"

echo 507 > "$control/ac-put-status"
worker bad-resident-refused "$spec_a"
rm "$control/ac-put-status"
expect bad-resident-refused 3 "status=failed" "failure=unavailable"
require_grep 'exec-action failed: could not replace remote cache entry .*invalid theory parent header' "$tmpdir/bad-resident-refused.log"
require_file "$tmpdir/worker-bad-resident-refused/actions/$key_a/manifest"
cmp "$tmpdir/bad-entry" "$remote_root/ac/$ac_a"

worker bad-resident "$spec_a"
expect bad-resident 0 "status=built"
require_grep 'replacing remote cache entry .*invalid theory parent header' "$tmpdir/bad-resident.log"
worker repaired-resident "$spec_a"
expect repaired-resident 0 "status=cached"

# A stale copy of the truncated entry is not a reason to overwrite a valid one.
cp "$tmpdir/bad-entry" "$control/ac-stale-$ac_a"
touch "$control/ac-stale-keep-$ac_a"
: > "$request_log"
rm -f "$control/no-cache-gets"
worker stale-bad-resident "$spec_a"
rm "$control/ac-stale-$ac_a" "$control/ac-stale-keep-$ac_a"
expect stale-bad-resident 0 "status=built"
require_grep "^$ac_a$" "$control/no-cache-gets"
require_no_grep "^PUT /ac/$ac_a$" "$request_log"

# A worker that still holds an entry the remote lost publishes it again
# before reporting it cached.
rm "$remote_root/ac/$ac_a"
worker "$(basename "$built_worker" | sed 's/^worker-//')" "$spec_a"
expect "$(basename "$built_worker" | sed 's/^worker-//')" 0 "status=cached"
require_file "$remote_root/ac/$ac_a"

# An obsolete resident with all its blobs should be replaced after rebuilding.
retired_cache=$tmpdir/retired-cache
mkdir -p "$retired_cache/actions/$key_a"
ln -s "$built_worker/blobs" "$retired_cache/blobs"
sed '/^proof-timeout=/d' "$built_worker/actions/$key_a/manifest" > "$retired_cache/actions/$key_a/manifest"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
  "$retired_cache" "$key_a" "$remote_root/cas" "$remote_root/ac/$ac_a"
worker retired-resident "$spec_a"
expect retired-resident 0 "status=built"
require_grep '^proof-timeout=' "$remote_root/ac/$ac_a"

# Likewise for a blob of the entry the remote lost.
lost_blob=$(grep -oE '[0-9a-f]{64}' "$remote_root/ac/$ac_a" | while read -r h; do
              [[ -f "$remote_root/cas/$h" ]] && { echo "$h"; break; }; done)
[[ -n "$lost_blob" ]] || { echo "no blob of A's entry in the remote" >&2; exit 1; }
rm "$remote_root/cas/$lost_blob"
echo 200 > "$control/cas-head-status-$lost_blob"
: > "$request_log"
worker "$(basename "$built_worker" | sed 's/^worker-//')" "$spec_a"
expect "$(basename "$built_worker" | sed 's/^worker-//')" 0 "status=cached"
require_file "$remote_root/cas/$lost_blob"
rm "$control/cas-head-status-$lost_blob"
for hash in $entry_blobs; do
  if [[ "$hash" != "$lost_blob" ]] && grep -Fqx "PUT /cas/$hash" "$request_log"; then
    echo "repair of $lost_blob re-uploaded a healthy output $hash" >&2
    exit 1
  fi
done

# An input the remote lost fails the action as missing, with its blob named,
# though the worker fetches inputs in parallel.
data_blob=$(sha256sum "$project/src/data.txt" | cut -d' ' -f1)
require_file "$remote_root/cas/$data_blob"
mv "$remote_root/cas/$data_blob" "$tmpdir/data.blob"
worker lost-input "$spec_b"
expect lost-input 3 "status=failed" "failure=input-missing" "missing=blob $data_blob"
# A failed hydrate still reports the steps it ran.
grep -qE "^phase-ms=(.*,)?hydrate:[0-9]+,(hyd[a-z]+:[0-9]+,)*hydprune:[0-9]+,hydprunen:[0-9]+,hydfiles:[0-9]+(,|\$)" "$tmpdir/lost-input.result" || {
  echo "lost-input's record lacks hydrate's steps:" >&2; cat "$tmpdir/lost-input.result" >&2; exit 1; }
mv "$tmpdir/data.blob" "$remote_root/cas/$data_blob"

# A resident dependency manifest must not hide a lost local payload.
link_hol_toolchain_cache "$tmpdir/worker-b"
cp -r "$built_worker/actions" "$built_worker/blobs" "$tmpdir/worker-b/"
dep_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$tmpdir/worker-b/actions/$key_a/manifest")
require_file "$tmpdir/worker-b/blobs/$dep_dat"
mv "$tmpdir/worker-b/blobs/$dep_dat" "$tmpdir/dep.dat"

worker b "$spec_b"
expect b 0 "status=built"
cmp "$tmpdir/dep.dat" "$tmpdir/worker-b/blobs/$dep_dat"
require_grep '^wall-ms=[0-9][0-9]*$' "$tmpdir/b.result"
for phase in hydrate hydclaim hydsetup hydfiles hyddeps hydcheck hydinst hydstale hydmisfit hydsave cutoff cutofflocal cutoffremote cutoffdone cutoffpair analyse hol check holload holscript holexport holleaves holtactics; do
  grep -qE "^phase-ms=(.*,)?$phase:[0-9]+(,|\$)" "$tmpdir/b.result" || {
    echo "b's record lacks phase $phase:" >&2; cat "$tmpdir/b.result" >&2; exit 1; }
done
PYTHONPATH="$HOLBUILD_ROOT/remote-exec" python3 - "$tmpdir/b.result" <<'PY'
import pathlib,sys
from remote_exec.formats import parse_result
timings=parse_result(pathlib.Path(sys.argv[1]).read_text()).timings
assert timings['started'] <= timings['holstart'] <= timings['holend'] <= timings['publishstart']
assert timings['publishstart'] <= timings['publishend'] <= timings['finished']
assert timings['started'] <= timings['logstart'] <= timings['logend'] <= timings['finished']
assert timings['rebuilt']==1
assert timings['holload'] <= timings['holend'] - timings['holstart']
assert timings['holscript'] + timings['holexport'] <= timings['holend'] - timings['holstart']
PY
# A corrupt local payload is fetched by the same verified path.
link_hol_toolchain_cache "$tmpdir/worker-c"
cp -r "$tmpdir/worker-b/actions" "$tmpdir/worker-b/blobs" "$tmpdir/worker-c/"
rm "$tmpdir/worker-c/blobs/$dep_dat"
printf 'corrupt dependency\n' > "$tmpdir/worker-c/blobs/$dep_dat"
dep_sml=$(awk '$1 == "blob" && $2 == "sml" { print $3 }' "$tmpdir/worker-c/actions/$key_a/manifest")
cp "$tmpdir/worker-c/blobs/$dep_sml" "$tmpdir/dep.sml"
rm "$tmpdir/worker-c/blobs/$dep_sml"
printf 'corrupt dependency\n' > "$tmpdir/worker-c/blobs/$dep_sml"
# Installing a dependency refreshes its entry and every blob it names, for
# the cache's LRU.
dep_blobs=$(awk '$1 == "blob" { print $3 }' "$tmpdir/worker-c/actions/$key_a/manifest")
for blob in $dep_blobs; do touch -d '3 days ago' "$tmpdir/worker-c/blobs/$blob"; done
touch -d '3 days ago' "$tmpdir/worker-c/actions/$key_a/manifest"
touch "$tmpdir/before-c"
# When worker c compresses a theory module its writer wrote, to publish it
# before storing it, a heap restore puts another copy of the module in the
# store, as a sibling worker's can (fetch_heap_modules): the shim saves the
# first such module and puts other bytes at its path in the store before
# the real zstd reads its input.  The store keeps the restored copy.  It also records
# whether worker c's action-root lock is free by then: the writer runs
# after exec-action lets the worker's next action have the root.  The
# probes take the lock, so concurrent compressions take turns.
zstd_shim=$tmpdir/zstd-shim
swapped=$tmpdir/swapped-modules
mkdir -p "$zstd_shim" "$swapped"
cat > "$zstd_shim/zstd" <<SH
#!/usr/bin/env bash
src=\${!#}
if [[ \$src == *.pmo ]]; then
  flock "$tmpdir/lock-probe" python3 -c 'import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("free")
except OSError:
    print("held")' "$tmpdir/worker-c/action.lock" >> "$tmpdir/lock-at-publish"
  [[ -e "$tmpdir/previous-let-go" ]] || echo "before the previous action let go" >> "$tmpdir/lock-at-publish"
  module=\$(dirname "\$(dirname "\$src")")/\$(basename "\$src")
  if [[ \$src == */.writer/*.pmo && -z \$(ls "$swapped") ]]; then
    cp "\$src" "$swapped/"
    printf 'another module\\n' > "\$module.swap"
    mv "\$module.swap" "\$module"
  fi
fi
exec "$(command -v zstd)" "\$@"
SH
chmod +x "$zstd_shim/zstd"
if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
  # A previous action of worker c still runs its work after its result for
  # 3 s: this one's writer waits for it.
  python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)
fcntl.lockf(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(3)
open(sys.argv[3], "w").close()' "$tmpdir/worker-c/post-result.lock" "$tmpdir/previous-holds" "$tmpdir/previous-let-go" &
  previous=$!
  until [[ -e "$tmpdir/previous-holds" ]]; do sleep 0.05; done
  requests_before_c=$(wc -l < "$request_log")
  HOLBUILD_TEST_LIBZSTD="$tmpdir/missing-libzstd" PATH="$zstd_shim:$PATH" worker c "$spec_c"
  wait "$previous"
else
  worker c "$spec_c"
fi
expect c 0 "status=built"
cmp "$tmpdir/dep.dat" "$tmpdir/worker-c/blobs/$dep_dat"
cmp "$tmpdir/dep.sml" "$tmpdir/worker-c/blobs/$dep_sml"
for refreshed in "$tmpdir/worker-c/actions/$key_a/manifest" $(printf "$tmpdir/worker-c/blobs/%s\n" $dep_blobs); do
  [[ $refreshed -nt "$tmpdir/before-c" ]] || { echo "worker c didn't refresh $refreshed" >&2; exit 1; }
done
if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
  [[ -n $(ls "$swapped") ]] || { echo "worker c compressed no theory module" >&2; exit 1; }
  # Each swapped module that was published was published with the bytes
  # the writer stored, under their digest.
  checked=0
  for original in "$swapped"/*; do
    module=$(basename "$original")
    for sha in $(sed -n "s/^blob=\([0-9a-f]*\) file $module\$/\1/p" "$remote_root"/ac/*); do
      [[ $(sha256sum < "$remote_root/cas/$sha" | cut -d' ' -f1) == "$sha" ]] || {
        echo "the published blob of $module doesn't match its digest $sha" >&2; exit 1; }
      if cmp -s "$original" "$remote_root/cas/$sha"; then checked=$((checked + 1)); fi
    done
  done
  [[ $checked -gt 0 ]] || { echo "worker c published none of the modules swapped under it" >&2; exit 1; }
  for original in "$swapped"/*; do
    for module in "$tmpdir"/worker-c/theory-modules/*/"$(basename "$original")"; do
      [[ $(< "$module") == 'another module' ]] ||
        { echo "worker c stored its module over the one restored meanwhile: $module" >&2; exit 1; }
      cp "$original" "$module.swap"
      mv "$module.swap" "$module"
    done
  done
fi
# The next theory child reads A and B's modules from the host's store.
if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
  for theory in A B; do
    compgen -G "$tmpdir/worker-c/theory-modules/*/*-$theory-*.pmo" > /dev/null || {
      echo "worker c wrote no module for $theory" >&2
      cat "$tmpdir/c.log" >&2
      exit 1
    }
  done
  compgen -G "$tmpdir/worker-c/theory-modules/*/base-theories" > /dev/null || {
    echo "worker c recorded no base-state theories" >&2; exit 1; }
  require_grep 'exec-action after the result (ms): .* modules_published=[1-9]' "$tmpdir/c.log"
  # A concurrent restore can install the module while the writer publishes it.
  published_modules=$(
    tail -n "+$((requests_before_c + 1))" "$request_log" |
      awk '$1 == "PUT" && $2 ~ /^\/ac\// { print $2 }' | sort -u |
      while IFS= read -r entry; do
        sed -n 's/^blob=[0-9a-f]* file \(.*\.pmo\)$/\1/p' "$remote_root$entry"
      done
  )
  [[ -n $published_modules ]] || { echo "worker c published no module entries" >&2; exit 1; }
  while IFS= read -r module; do
    compgen -G "$tmpdir/worker-c/theory-modules/*/$module" > /dev/null || {
      echo "worker c's published module $module is missing from its store" >&2; exit 1; }
  done <<< "$published_modules"
  [[ -z $(find "$tmpdir/worker-c/action" -name 'theory-module-writer*') ]] || {
    echo "worker c's writer left its files in the action root" >&2; exit 1; }
  [[ -s "$tmpdir/lock-at-publish" && -z $(grep -v '^free$' "$tmpdir/lock-at-publish") ]] || {
    echo "worker c's writer ran holding the action-root lock, or before the previous action let go:" >&2
    cat "$tmpdir/lock-at-publish" >&2; exit 1; }
  [[ -z $(compgen -G "$tmpdir/worker-c/module-writer-*") ]] || {
    echo "worker c's writer left its root" >&2; exit 1; }
  [[ ! -e "$tmpdir/worker-c/checkpoints" ]] || {
    echo "worker c's action left its checkpoints after the result" >&2; exit 1; }
  # The next child on worker c loads A and B from those modules, not from
  # their .dat files.
  cat > "$project/src/DScript.sml" <<SML
Theory D
Ancestors B

val _ = if length (PolyML.SaveState.showLoadedModules ()) >= 2 then ()
        else raise Fail "D's child loaded no theory modules"

Theorem d_thm:
  T
Proof
  ACCEPT_TAC b_thm
QED
SML
  exec_action_client action-spec --upload DTheory > "$tmpdir/batch-d.txt"
  worker c "$(action_field "$tmpdir/batch-d.txt" worker:DTheory 4)"
  expect c 0 "status=built"
  rm "$project/src/DScript.sml"
  # A failed action fills the store too: a theory's failing attempts are
  # what most often run again on the host.
  cat > "$project/src/FScript.sml" <<'SML'
Theory F
Ancestors B

Theorem f_thm:
  F
Proof
  ACCEPT_TAC b_thm
QED
SML
  exec_action_client action-spec --upload FTheory > "$tmpdir/batch-f.txt"
  worker f "$(action_field "$tmpdir/batch-f.txt" worker:FTheory 4)"
  expect f 1 "status=failed" "failure=proof"
  for theory in A B; do
    compgen -G "$tmpdir/worker-f/theory-modules/*/*-$theory-*.pmo" > /dev/null || {
      echo "worker f wrote no module for $theory after a failed action" >&2
      cat "$tmpdir/f.log" >&2
      exit 1
    }
  done
  # Another host with worker c's paths, and so its toolchain, fetches
  # the modules worker c published before its first child, which loads A
  # and B from them.
  mv "$tmpdir/worker-c" "$tmpdir/worker-c.first"
  worker c "$(action_field "$tmpdir/batch-f.txt" worker:FTheory 4)"
  expect c 1 "status=failed" "failure=proof"
  rm "$project/src/FScript.sml"
  require_grep 'holmodhitn=2 holmodmissn=0 holmodwriten=0' "$tmpdir/c.log"
  rm -rf "$tmpdir/worker-c"
  mv "$tmpdir/worker-c.first" "$tmpdir/worker-c"
elif [[ ! -e "$HOLDIR/tools-poly/poly/theory_modules.ML" ]]; then
  # A HOL without the module helper starts no writer, which alone makes
  # the store.
  [[ ! -e "$tmpdir/worker-c/theory-modules" ]] || {
    echo "worker c started a module writer for a HOL without modules" >&2; exit 1; }
fi

# The next action on worker c keeps the dependencies it names again, here
# A, and removes the rest; a dependency whose local entry changed since is
# installed again, and without its records the worker empties the root.
write_action_theorem "$project" A2 A a2_thm 'ACCEPT_TAC a_thm'
exec_action_client action-spec --upload A2Theory > "$tmpdir/batch-a2.txt"
spec_a2=$(action_field "$tmpdir/batch-a2.txt" worker:A2Theory 4)
resident_stem() { awk -F'\t' -v want="$1" '$1 == "theory" && $3 ~ want { print $2 }' "$tmpdir/worker-c/action-resident"; }
stem_a=$(resident_stem 'ATheory$')
stem_b=$(resident_stem 'BTheory$')
[[ -n "$stem_a" && -n "$stem_b" ]] || { cat "$tmpdir/worker-c/action-resident" >&2; exit 1; }
# The early cutoff reads these hashes, with load manifest paths relative to the action root.
for stem in "$stem_a" "$stem_b"; do
  recorded=$(awk -F'\t' -v stem="$stem" '$1 == "theory" && $2 == stem { print $10 }' "$tmpdir/worker-c/action-resident")
  files=$(
    for suffix in sig sml ui uo; do
      exec_action_output_hash "$stem.$suffix" "$tmpdir/worker-c/action"
    done | paste -sd,
  )
  [[ "$recorded" == "$files" ]] || { echo "record of $stem: $recorded; files: $files" >&2; exit 1; }
done
inode_a=$(stat -c %i "$stem_a.dat")
# Held, so that a reinstall can't get the same inode back.
ln "$stem_a.dat" "$tmpdir/a-held.dat"
key_b=$(action_field "$tmpdir/batch.txt" worker:BTheory 2)
manifest_a=$tmpdir/worker-c/actions/$key_a/manifest
manifest_b=$tmpdir/worker-c/actions/$key_b/manifest
rm -f -- "$manifest_a.stat-v1"
sleep 1.1
worker c "$spec_c"
expect c 0
require_grep '^phase-ms=.*hydrehashmissing:[1-9]' "$tmpdir/c.result"
require_grep "$(sha256sum < "$manifest_b" | cut -d' ' -f1)$" "$manifest_b.stat-v1"
require_grep "$(sha256sum < "$manifest_a" | cut -d' ' -f1)$" "$manifest_a.stat-v1"
ln "$manifest_a.stat-v1" "$tmpdir/stats-held"
worker c "$spec_a2"
expect c 0
[[ $(stat -c %i "$stem_a.dat") == "$inode_a" ]] || { echo "worker c installed A again" >&2; exit 1; }
[[ ! -e "$stem_b.dat" && -z $(resident_stem 'BTheory$') ]] || { echo "worker c kept B, which A2 doesn't name" >&2; exit 1; }
# A kept dependency's manifest hash is recorded by the manifest's stat once
# the manifest is more than a second older than the hydrate, and trusted
# while the stat is unchanged; a change to the manifest still shows.
[[ "$manifest_a.stat-v1" -ef "$tmpdir/stats-held" ]] || {
  echo "worker c rewrote unchanged manifest stats after a smaller action" >&2; exit 1; }
worker c "$spec_a2"
expect c 0
[[ $(stat -c %i "$stem_a.dat") == "$inode_a" ]] || { echo "worker c installed A again on its recorded stat" >&2; exit 1; }
grep -qE "^phase-ms=(.*,)?hydstatn:[1-9][0-9]*(,|\$)" "$tmpdir/c.result" || {
  echo "worker c hashed every manifest again despite its recorded stats:" >&2; cat "$tmpdir/c.result" >&2; exit 1; }
printf 'damaged validation stamp\n' > "$manifest_a.stat-v1"
worker c "$spec_a2"
expect c 0
require_grep '^phase-ms=.*hydrehashinvalid:[1-9]' "$tmpdir/c.result"
[[ $(stat -c %i "$stem_a.dat") == "$inode_a" ]] || { echo "worker c installed A again after rehashing its manifest" >&2; exit 1; }
printf '\n' >> "$manifest_a"
worker c "$spec_a2"
expect c 0
grep -qE "^phase-ms=(.*,)?hydinstn:[1-9][0-9]*(,|\$)" "$tmpdir/c.result" || {
  echo "worker c counted no install:" >&2; cat "$tmpdir/c.result" >&2; exit 1; }
[[ $(stat -c %i "$stem_a.dat") != "$inode_a" ]] || { echo "worker c kept A after its entry changed" >&2; exit 1; }
# The previous reader could retain a malformed dependency with no recorded
# parent hashes. Its record still matches the local manifest and installed files.
worker_cache=$tmpdir/worker-c
truncate_cached_theory_header "$worker_cache" "$key_a"
legacy_manifest=$worker_cache/actions/$key_a/manifest
legacy_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$legacy_manifest")
legacy_source=$(sha256sum "$legacy_manifest" | cut -d' ' -f1)
cp --remove-destination "$worker_cache/blobs/$legacy_dat" "$stem_a.dat"
cp "$remote_root/ac/$ac_a" "$tmpdir/valid-a"
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
  "$worker_cache" "$key_a" "$remote_root/cas" "$remote_root/ac/$ac_a"
awk -v stem="$stem_a" -v source="$legacy_source" '
  BEGIN { FS = OFS = "\t" }
  NR == 1 { $0 = "holbuild-action-resident-v1" }
  $1 == "theory" && $2 == stem { $5 = source; $9 = "-" }
  { print }
' "$worker_cache/action-resident" > "$worker_cache/legacy-records"
mv "$worker_cache/legacy-records" "$worker_cache/action-resident"
touch "$worker_cache/action/.holbuild/obj/stray"
worker c "$spec_a2"
expect c 3 "failure=input-missing" "missing=theory $key_a"
require_grep 'invalid theory parent header' "$tmpdir/c.result"
mv "$tmpdir/valid-a" "$remote_root/ac/$ac_a"
[[ ! -e "$worker_cache/action/.holbuild/obj/stray" ]] || { echo "worker c kept an outdated root" >&2; exit 1; }
# A release that keeps no records removes the root around its actions; the
# records go once the root is emptied, even when the action then fails.
rm -rf "$tmpdir/worker-c/action"
worker c "$spec_a2"
expect c 0
rm -rf "$tmpdir/worker-c/action"
worker c "$(printf 'absent' | sha256sum | cut -d' ' -f1)"
expect c 4 "status=failed" "failure=spec-rejected"
worker c "$spec_a2"
expect c 0
# A file where the previous action had a directory of the same name: the
# directory a removed file leaves empty goes with it, as in a cold root.
printf 'payload\n' > "$tmpdir/payload"
payload=$(sha256sum "$tmpdir/payload" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/payload" "$remote_url/cas/$payload"
for path in extra/item extra; do
  python3 - "$project/.holbuild/action-specs/$spec_a2" "$tmpdir/nested" "$path" "$payload" <<'PY'
import sys
head, text = open(sys.argv[1], "rb").read().split(b"\naction-text\n", 1)
head += b"\nfile library .holbuild/action-src/worker/" + sys.argv[3].encode() + b" " + sys.argv[4].encode() + b" 8"
open(sys.argv[2], "wb").write(head + b"\naction-text\n" + text)
PY
  spec_nested=$(sha256sum "$tmpdir/nested" | cut -d' ' -f1)
  curl -fsS -X PUT --data-binary "@$tmpdir/nested" "$remote_url/cas/$spec_nested"
  worker c "$spec_nested"
  expect c 0
done
# Extra outputs a dependency's records don't name, as an early cutoff
# restores under the action's earlier key, go at the next hydrate.
orphan="$tmpdir/worker-c/action/.holbuild/action-extra/$(printf 'orphan' | sha256sum | cut -d' ' -f1)"
mkdir -p "$orphan/results"
worker c "$spec_a2"
expect c 0
[[ ! -e "$orphan" ]] || { echo "worker c kept extra outputs nobody records" >&2; exit 1; }
require_file "$tmpdir/worker-c/action/.holbuild/action-extra/$key_a/results/A.nsv"
# Two dependencies in one directory, both replaced in one hydrate: each
# install's directory must survive the removal of the other's old copy.
worker c "$spec_c"
expect c 0
stem_a=$(resident_stem 'ATheory$')
stem_b=$(resident_stem 'BTheory$')
[[ -n "$stem_a" && -n "$stem_b" && $(dirname "$stem_a") == $(dirname "$stem_b") ]] || {
  cat "$tmpdir/worker-c/action-resident" >&2; exit 1; }
inode_a=$(stat -c %i "$stem_a.dat")
inode_b=$(stat -c %i "$stem_b.dat")
ln -f "$stem_a.dat" "$tmpdir/a-held.dat"
ln -f "$stem_b.dat" "$tmpdir/b-held.dat"
printf '\n' >> "$tmpdir/worker-c/actions/$key_a/manifest"
printf '\n' >> "$tmpdir/worker-c/actions/$key_b/manifest"
worker c "$spec_c"
expect c 0
[[ $(stat -c %i "$stem_a.dat") != "$inode_a" && $(stat -c %i "$stem_b.dat") != "$inode_b" ]] || {
  echo "worker c kept A or B after their entries changed" >&2; exit 1; }
# A dependency or library manifest the records keep whose files went
# missing since is restored, not trusted: HOL reads the .hol/objs copies.
stem_a=$(resident_stem 'ATheory$')
lib_ui=$(awk -F'\t' '$1 == "manifest" && $2 ~ /helperLib\.ui$/ { print $2 }' "$tmpdir/worker-c/action-resident")
[[ -n "$stem_a" && -n "$lib_ui" ]] || { cat "$tmpdir/worker-c/action-resident" >&2; exit 1; }
lost_a=$(dirname "$stem_a")/.hol/objs/ATheory.ui
lost_lib=$(dirname "$lib_ui")/.hol/objs/helperLib.ui
rm "$lost_a" "$lost_lib"
worker c "$spec_c"
expect c 0
require_file "$lost_a"
require_file "$lost_lib"
require_grep "the action root lost $lost_a" "$tmpdir/c.log"
require_grep "the action root lost $lost_lib" "$tmpdir/c.log"

# The original checkout restores all three results without building.
exec_action_client build CTheory > "$tmpdir/client.log" 2>&1 || { cat "$tmpdir/client.log" >&2; exit 1; }
for theory in A B C; do
  require_grep "${theory}Theory restored from cache" "$tmpdir/client.log"
done
require_grep "A result" "$project/src/results/A.nsv"

# Proof failures and tactic timeouts are final failures (exit 1).
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors A

val _ = ((raise mk_HOL_ERR "Optional" "branch" "handled diagnostic")
         handle e as HOL_ERR _ => print (Feedback.exn_to_string e));
Theorem d_continued:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = print (String.concat (List.tabulate (16, fn _ => "continued output\n")));

Theorem d_bad:
  F
Proof
  FAIL_TAC "terminal proof failure"
QED
SML
cat > "$project/src/EScript.sml" <<'SML'
Theory E
Ancestors A

fun slow_tac g = (OS.Process.sleep (Time.fromReal 2.0); ACCEPT_TAC TRUTH g);

Theorem e_slow:
  T
Proof
  slow_tac
QED
SML
exec_action_client action-spec --upload DTheory > "$tmpdir/batch-d.txt"
exec_action_client action-spec --upload --tactic-timeout 0.5 ETheory > "$tmpdir/batch-e.txt"
spec_d=$(action_field "$tmpdir/batch-d.txt" worker:DTheory 4)

# A failure around the HOL child, here a machine memory budget no child fits
# in, is an infrastructure failure (exit 3), not a proof failure.
link_hol_toolchain_cache "$tmpdir/worker-budget"
mkdir -p "$tmpdir/coop" "$tmpdir/cwd-budget"
set +e
(cd "$tmpdir/cwd-budget" &&
   HOLBUILD_CACHE=$tmpdir/worker-budget "$HOLBUILD_BIN" --remote-cache "$remote_url" \
     --cooperate-dir "$tmpdir/coop" --machine-max-mem 1024 --child-charge 2048 \
     exec-action "$spec_d" --cache-limit-gb 1000 --result "$tmpdir/budget.result") \
  > "$tmpdir/budget.log" 2>&1
worker_status=$?
set -e
expect budget 3 "status=failed" "failure=internal"
require_grep "exceeds the machine budget" "$tmpdir/budget.log"
if grep -q '^log=' "$tmpdir/budget.result"; then
  echo "pre-HOL failure published an unvalidated action log" >&2
  exit 1
fi

# HOL missing a file under the action root that the hydrate put there is no
# proof failure: it is retried (exit 3), and the root's records go, so the
# next action starts from an empty root.  Once HOL runs, the script waits
# for the test to remove a load manifest the hydrate fetched, then loads it.
lost_lib=$tmpdir/worker-lost/action/.holbuild/action-src/worker/src/lostLib
mkdir -p "$project/src/.hol/objs"
: > "$project/src/.hol/objs/lostLib.ui"
: > "$project/src/.hol/objs/lostLib.uo"
cat > "$project/src/LostScript.sml" <<SML
Theory Lost
Ancestors bool

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps [".hol/objs/lostLib.ui", ".hol/objs/lostLib.uo"]
val _ = TextIO.closeOut (TextIO.openOut "lost-started")
val _ =
  let
    fun wait 0 = ()
      | wait n = if OS.FileSys.access ("lost-go", []) then () else (OS.Process.sleep (Time.fromMilliseconds 50); wait (n - 1))
  in wait 1200 end
val _ = let val f = load in f "$lost_lib" end
SML
exec_action_client action-spec --upload LostTheory > "$tmpdir/batch-lost.txt"
spec_lost=$(action_field "$tmpdir/batch-lost.txt" worker:LostTheory 4)
(worker lost "$spec_lost"; echo "$worker_status" > "$tmpdir/lost.status") &
lost_pid=$!
background+=("$lost_pid")
started=
for _ in $(seq 1200); do
  started=$(find "$tmpdir/worker-lost/action/.holbuild/stage" -name lost-started 2>/dev/null | head -n 1 || true)
  [[ -n "$started" ]] && break
  sleep 0.1
done
[[ -n "$started" ]] || { echo "Lost's script never started" >&2; cat "$tmpdir/lost.log" >&2; exit 1; }
rm "$(dirname "$lost_lib")/.hol/objs/lostLib.ui"
touch "$(dirname "$started")/lost-go"
wait "$lost_pid"
worker_status=$(cat "$tmpdir/lost.status")
expect lost 3 "status=failed" "failure=internal"
require_grep "the action root lost a file the hydrate restored" "$tmpdir/lost.log"
[[ ! -e "$tmpdir/worker-lost/action-resident" ]] || { echo "a root that lost a file kept its records" >&2; exit 1; }

# A file under the root that the hydrate never put there is the script's
# own error, and the root keeps its records.
cat > "$project/src/LostScript.sml" <<SML
Theory Lost
Ancestors bool
val _ = let val f = load in f "$tmpdir/worker-lost/action/.holbuild/obj/gone" end
SML
exec_action_client action-spec --upload LostTheory > "$tmpdir/batch-lost.txt"
worker lost "$(action_field "$tmpdir/batch-lost.txt" worker:LostTheory 4)"
expect lost 1 "status=failed" "failure=proof"
require_file "$tmpdir/worker-lost/action-resident"
rm -r "$project/src/LostScript.sml" "$project/src/.hol"

# A malformed one-line theorem has no QED, so it gets no boundary and HOL
# reads it as written.  Its source diagnostic must reach the action log.
cat > "$project/src/InlineScript.sml" <<'SML'
Theory Inline
Ancestors bool
Theorem marker: T Proof simp[] QED
SML
exec_action_client action-spec --upload InlineTheory > "$tmpdir/batch-inline.txt"
worker inline "$(action_field "$tmpdir/batch-inline.txt" worker:InlineTheory 4)"
expect inline 1 "status=failed" "failure=proof"
log_sha=$(result_log_hash "$tmpdir/inline.result")
[[ -n "$log_sha" ]] || { echo "malformed source has no action log" >&2; exit 1; }
curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/inline-action.log"
require_grep "unclosed quotation" "$tmpdir/inline-action.log"
require_grep "InlineScript.sml:" "$tmpdir/inline-action.log"
if grep -q "bad analyser boundary record" "$tmpdir/inline-action.log"; then
  echo "malformed source lost its empty boundary field" >&2
  exit 1
fi

worker d "$spec_d"
expect d 1 "status=failed" "failure=proof"
log_sha=$(result_log_hash "$tmpdir/d.result")
curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/d-action.log"
require_grep "d_bad" "$tmpdir/d-action.log"
require_grep 'Saved theorem .*"d_continued"' "$tmpdir/d-action.log"
require_grep 'handled diagnostic' "$tmpdir/d-action.log"
python3 - "$tmpdir/d-action.log" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text()
summary = text.split('\nholbuild: exec-action failed: ', 1)[1].split('child failure:\n', 1)[1]
assert summary.startswith('Exception raised at boolLib.store_thm_at:'), summary
assert 'terminal proof failure' in summary, summary
assert 'handled diagnostic' not in summary, summary
PY
# The summary leaves out the runtime's phases line, and the record counts the
# phases lines of the child's output (the preload's and the runtime's) once.
PYTHONPATH="$HOLBUILD_ROOT/remote-exec" python3 - "$tmpdir/d-action.log" "$tmpdir/d.result" <<'PY'
import collections, pathlib, sys
from remote_exec.formats import parse_result

raw, summary = pathlib.Path(sys.argv[1]).read_text().split('\nholbuild: exec-action failed: ', 1)
prefix = 'holbuild hol-phases '
lines = [line for line in raw.splitlines() if line.startswith(prefix)]
runtime = [line for line in lines if ' holloadend=' in line]
assert len(runtime) == 1 and runtime[0] not in summary.splitlines(), (lines, summary)
expected = collections.Counter()
for line in lines:
    for item in line[len(prefix):].split():
        name, value = item.split('=')
        if name not in ('holloadend', 'holscriptstart', 'holscriptend', 'holexportend', 'holpartend', 'holexitmark'):
            expected[name] += int(value)
assert expected['holcompiledn'] > 0, lines
timings = parse_result(pathlib.Path(sys.argv[2]).read_text()).timings
for name, value in expected.items():
    assert timings[name] == value, (name, value, timings)
PY

cp "$HOLBUILD_ROOT/tests/fixtures/TerminalFailureScript.sml" "$project/src/TerminalFailureScript.sml"
exec_action_client action-spec --upload TerminalFailureTheory > "$tmpdir/batch-terminal.txt"
worker terminal "$(action_field "$tmpdir/batch-terminal.txt" worker:TerminalFailureTheory 4)"
expect terminal 1 "status=failed" "failure=proof"
log_sha=$(result_log_hash "$tmpdir/terminal.result")
curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/terminal-action.log"
python3 - "$tmpdir/terminal-action.log" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text()
assert 'handled diagnostic' in text and 'Saved theorem' in text, text
summary = text.split('\nholbuild: exec-action failed: ', 1)[1].split('child failure:\n', 1)[1]
assert summary.startswith('Uncaught exception'), summary
assert 'terminal child failure' in summary.splitlines()[0], summary
assert 'preceding HOL output:' in summary and 'HOL message: terminal context' in summary, summary
assert 'handled diagnostic' not in summary, summary
assert len(summary.strip().splitlines()) <= 12, summary
PY
worker e "$(action_field "$tmpdir/batch-e.txt" worker:ETheory 4)"
expect e 1 "status=failed" "failure=tactic-timeout"

# A HOL child killed by a signal leaves no diagnostic of its own: the action's
# log says how it died and how large the child grew, and names no path in the
# action root, which is emptied.
cat > "$project/src/KilledScript.sml" <<'SML'
Theory Killed
Ancestors bool

val _ = Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill);
SML
exec_action_client action-spec --upload KilledTheory > "$tmpdir/batch-killed.txt"
worker killed "$(action_field "$tmpdir/batch-killed.txt" worker:KilledTheory 4)"
expect killed 3 "status=failed" "failure=internal"
log_sha=$(result_log_hash "$tmpdir/killed.result")
[[ -n "$log_sha" ]] || { echo "the killed action has no log" >&2; cat "$tmpdir/killed.result" >&2; exit 1; }
curl -fsS "$remote_url/cas/$log_sha" > "$tmpdir/killed-action.log"
require_grep "HOL was killed by signal 9 (SIGKILL)" "$tmpdir/killed-action.log"
require_grep "largest child resident set so far: [1-9][0-9]* MB" "$tmpdir/killed-action.log"
if grep -q "instrumented log:" "$tmpdir/killed-action.log"; then
  echo "the action log names a path in the emptied action root" >&2
  cat "$tmpdir/killed-action.log" >&2
  exit 1
fi

# A failure after the export still reports the peak the exporter measured.
cat > "$project/src/UnwrittenScript.sml" <<'SML'
Theory Unwritten
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["results/unwritten.txt"]
SML
exec_action_client action-spec --upload UnwrittenTheory > "$tmpdir/batch-unwritten.txt"
worker unwritten "$(action_field "$tmpdir/batch-unwritten.txt" worker:UnwrittenTheory 4)"
expect unwritten 3 "status=failed"
require_grep '^peak-rss-mb=[1-9][0-9]*$' "$tmpdir/unwritten.result"

# Default action specs enable theorem checkpoints for dependencies too.
write_action_theorem "$project" F '' f_thm 'simp[]'
write_action_theorem "$project" G F g_thm 'ACCEPT_TAC f_thm'
exec_action_client action-spec --upload GTheory > "$tmpdir/batch-g.txt"
spec_f=$(action_field "$tmpdir/batch-g.txt" worker:FTheory 4)
spec_g=$(action_field "$tmpdir/batch-g.txt" worker:GTheory 4)
for spec in "$spec_f" "$spec_g" "$spec_a" "$spec_d"; do
  if grep -q 'theorem-checkpoints' "$project/.holbuild/action-specs/$spec"; then
    echo "a default spec disables theorem checkpoints" >&2
    exit 1
  fi
done
worker f "$spec_f"
expect f 0 "spec=$spec_f" "status=built"
[[ ! -e "$tmpdir/worker-f/checkpoints" ]] || { echo "the non-target worker retained private checkpoints" >&2; exit 1; }

# A warm worker's local copies go out of date when the remote's entries for
# their keys change, as for a nondeterministic theory built twice: the worker
# replaces them by the remote's in the same attempt.  stale_worker NAME
# THEORY: a worker cache holding THEORY and its ancestors built apart from the
# remote, from a copy of the project.
cat > "$project/src/NScript.sml" <<'SML'
Theory N
Ancestors bool

val _ = save_thm ("n" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), TRUTH);
SML
for theory in M:N P:M; do
  write_action_theorem "$project" "${theory%%:*}" "${theory##*:}" "${theory%%:*}_thm" 'simp[]'
done
stale_worker() {
  mkdir -p "$tmpdir/copy-$1"
  cp -r "$project/src" "$project/holproject.toml" "$tmpdir/copy-$1/"
  link_hol_toolchain_cache "$tmpdir/worker-$1"
  (cd "$tmpdir/copy-$1" && HOLBUILD_CACHE=$tmpdir/worker-$1 "$HOLBUILD_BIN" build "$2") \
    > "$tmpdir/copy-$1.log" 2>&1 || { cat "$tmpdir/copy-$1.log" >&2; exit 1; }
}
stale_worker stale-deps MTheory
stale_worker stale-own MTheory
exec_action_client action-spec --upload MTheory > "$tmpdir/batch-m.txt"
spec_m=$(action_field "$tmpdir/batch-m.txt" worker:MTheory 4)
key_n=$(action_field "$tmpdir/batch-m.txt" worker:NTheory 2)
exec_action_client build MTheory > "$tmpdir/remote-m.log" 2>&1 || { cat "$tmpdir/remote-m.log" >&2; exit 1; }
exec_action_client action-spec --upload PTheory > "$tmpdir/batch-p.txt"
spec_p=$(action_field "$tmpdir/batch-p.txt" worker:PTheory 4)
[[ -n $spec_m && -n $key_n && -n $spec_p ]] || { cat "$tmpdir/batch-m.txt" "$tmpdir/batch-p.txt" >&2; exit 1; }

# The worker's NTheory and MTheory differ from the remote's: it restores the
# remote's and builds PTheory.
worker stale-deps "$spec_p"
expect stale-deps 0 "spec=$spec_p" "status=built"

# The worker's MTheory doesn't fit the remote's NTheory, which it doesn't
# hold: it restores the remote's MTheory rather than building it.
rm "$tmpdir/worker-stale-own/actions/$key_n/manifest"
worker stale-own "$spec_m"
expect stale-own 0 "spec=$spec_m" "status=cached"

# A cache in front of the remote's store (a host's bazel-remote over S3) can
# keep serving an entry the store has since replaced: here the worker's own
# MTheory, built against another NTheory than the remote's.  A worker that
# finds such a copy doesn't fit its parents asks the cache to check it with
# the store (the fixture then stops serving it), and takes the store's in the
# same attempt.  stale_host NAME: a stale worker whose MTheory the cache
# serves, holding no NTheory.
key_m=$(action_field "$tmpdir/batch-m.txt" worker:MTheory 2)
ac_m=$(exec_action_cache_key "$key_m")
stale_host() {
  stale_worker "$1" MTheory
  rm "$tmpdir/worker-$1/actions/$key_n/manifest"
  python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" \
    "$tmpdir/worker-$1" "$key_m" "$remote_root/cas" "$control/ac-stale-$ac_m"
}
revalidated() {
  [[ ! -e "$control/ac-stale-$ac_m" ]] || {
    echo "worker $1 didn't ask the cache to check its copy of MTheory" >&2; cat "$tmpdir/$1.log" >&2; exit 1; }
}
# As a parent of the theory to build.
cat > "$project/src/SScript.sml" <<'SML'
Theory S
Ancestors M

Theorem s_thm: T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload STheory > "$tmpdir/batch-s.txt"
spec_s=$(action_field "$tmpdir/batch-s.txt" worker:STheory 4)
[[ -n $spec_s ]] || { cat "$tmpdir/batch-s.txt" >&2; exit 1; }
rm "$project/src/SScript.sml"
stale_host stale-host-dep
worker stale-host-dep "$spec_s"
expect stale-host-dep 0 "spec=$spec_s" "status=built"
revalidated stale-host-dep
[[ $(exec_action_phase_ms stale-host-dep cacheinstallmanifestretryn) == 2 ]]
# Hydrate cached dependencies without preload objects so the misfit
# pass revalidates both manifests on their first remote read.
stale_host first-remote-deps
worker first-remote-deps "$(action_field "$tmpdir/batch-m.txt" worker:NTheory 4)"
expect first-remote-deps 0 "status=cached"
sed '/^load object /d' "$project/.holbuild/action-specs/$spec_s" > "$tmpdir/first-remote-spec"
first_remote_spec=$(sha256sum "$tmpdir/first-remote-spec" | cut -d' ' -f1)
curl -fsS -X PUT --data-binary "@$tmpdir/first-remote-spec" "$remote_url/cas/$first_remote_spec"
: > "$request_log"
rm -f "$control/no-cache-gets"
worker first-remote-deps "$first_remote_spec"
expect first-remote-deps 0 "status=cached"
revalidated first-remote-deps
ac_n=$(exec_action_cache_key "$key_n")
require_grep "^$ac_n$" "$control/no-cache-gets"
[[ $(grep -cx "GET /ac/$ac_n" "$request_log") == 1 ]]
if grep -q '^cacheinstall.*retry' <<< "$(exec_action_phases first-remote-deps)"; then
  echo "the first dependency manifest reads were counted as retries" >&2
  cat "$tmpdir/first-remote-deps.result" >&2
  exit 1
fi
# As the theory itself, which it then restores rather than builds; through
# the curl command, as without libcurl.
stale_host stale-host-own
HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so worker stale-host-own "$spec_m"
expect stale-host-own 0 "spec=$spec_m" "status=cached"
revalidated stale-host-own
# A worker whose copies fit asks for no check.
rm -f "$control/no-cache-gets"
worker fresh-own "$spec_m"
expect fresh-own 0 "spec=$spec_m" "status=cached"
[[ ! -e "$control/no-cache-gets" ]] || {
  echo "a worker with no misfit asked the cache to check entries:" >&2; cat "$control/no-cache-gets" >&2; exit 1; }

# Likewise for a parent the theory loads only through a project library's
# implementation, behind its signature.
cat > "$project/src/nLib.sig" <<'SML'
signature nLib = sig val loaded : bool end
SML
cat > "$project/src/nLib.sml" <<'SML'
structure nLib :> nLib = struct local open NTheory in val loaded = true end end
SML
cat > "$project/src/QScript.sml" <<'SML'
Theory Q
Ancestors bool
Libs nLib

Theorem q_thm:
  T
Proof
  simp[]
QED
SML
stale_worker stale-lib NTheory
exec_action_client action-spec --upload QTheory > "$tmpdir/batch-q.txt"
spec_q=$(action_field "$tmpdir/batch-q.txt" worker:QTheory 4)
[[ -n $spec_q ]] || { cat "$tmpdir/batch-q.txt" >&2; exit 1; }
worker stale-lib "$spec_q"
expect stale-lib 0 "spec=$spec_q" "status=built"

# If both stores lose a payload, discard the dead local manifest so a later
# attempt can restore a rebuilt entry whose outputs differ (N is nondeterministic).
cat > "$project/src/RScript.sml" <<'SML'
Theory R
Ancestors N

Theorem r_thm: T
Proof
  simp[]
QED
SML
exec_action_client action-spec --upload RTheory > "$tmpdir/batch-r.txt"
spec_r=$(action_field "$tmpdir/batch-r.txt" worker:RTheory 4)
[[ -n $spec_r ]] || { cat "$tmpdir/batch-r.txt" >&2; exit 1; }
old_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$tmpdir/worker-stale-deps/actions/$key_n/manifest")
rm "$tmpdir/worker-stale-deps/blobs/$old_dat"
mv "$remote_root/cas/$old_dat" "$tmpdir/old-n.dat"
# A worker still holding N in its action root needs neither payload; this
# one must restore it.
rm "$tmpdir/worker-stale-deps/action-resident"
worker stale-deps "$spec_r"
expect stale-deps 3 "status=failed" "failure=input-missing" "missing=theory $key_n"
[[ ! -f "$tmpdir/worker-stale-deps/actions/$key_n/manifest" ]] || {
  echo "the worker retained the dead dependency manifest" >&2; exit 1; }

stale_worker replacement NTheory
new_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$tmpdir/worker-replacement/actions/$key_n/manifest")
[[ $old_dat != "$new_dat" ]] || { echo "N did not produce replacement outputs" >&2; exit 1; }
# Publish that independently checked replacement to the fixture cache.
python3 "$SCRIPT_DIR/../../fixtures/remote_cache_entry.py" "$tmpdir/worker-replacement" "$key_n" "$remote_root/cas" \
  "$remote_root/ac/$(exec_action_cache_key "$key_n")"
worker stale-deps "$spec_r"
expect stale-deps 0 "status=built"
cmp "$tmpdir/worker-replacement/blobs/$new_dat" "$tmpdir/worker-stale-deps/blobs/$new_dat"

# Every line after a result says what the module writer did, or why none ran.
untraced=$(grep -h "exec-action after the result (ms):" "$tmpdir"/*.log | grep -v " modules_writer=" || true)
[[ -z $untraced ]] || { echo "an after-result line has no module writer field:" >&2; echo "$untraced" >&2; exit 1; }
grep -q "exec-action after the result (ms):" "$tmpdir"/*.log || { echo "no after-result line" >&2; exit 1; }
