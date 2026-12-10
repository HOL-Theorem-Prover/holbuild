#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}"; cleanup_temp_dir "$tmpdir"' EXIT
remote_root=$tmpdir/remote
control=$tmpdir/control
state=$tmpdir/coordinator
project=$tmpdir/project
start_remote_cache_server "$remote_root" "$tmpdir/server" "$control"
use_case_cache "$tmpdir/client"
link_hol_toolchain_cache "$tmpdir/worker"
mkdir -p "$state" "$tmpdir/work"
cat > "$tmpdir/run-batch" <<RUN
#!/usr/bin/env bash
set -euo pipefail
source "$SCRIPT_DIR/../../lib.sh"
source "$SCRIPT_DIR/../../lib/remote_exec.sh"
mapfile -t inline < <(inline_blob_args "\$1")
cd "$tmpdir/work"
awk '\$1 == "action" { print \$2, \$4, \$5 }' "\$1" | while read -r key spec theory; do
  result="$state/result-\$key"
  HOLBUILD_CACHE="$tmpdir/worker" "$HOLBUILD_BIN" --remote-cache "$remote_url" \\
    exec-action "\$spec" --result "\$result" --cache-limit-gb 1000 "\${inline[@]}" >> "$tmpdir/worker.log" 2>&1
  if [[ \$theory == rnm:BTheory && -f "$state/after-b" ]]; then
    ac=\$(exec_action_cache_key "\$key")
    case \$(< "$state/after-b") in
      ancestor) rm "\$(< "$state/ancestor-blob")" ;;
      stale) cp "$state/older-b-ac" "$control/ac-stale-\$ac" ;;
      submitted) rm "$remote_root/ac/\$ac" ;;
    esac
    echo "\$ac" > "$state/checked-ac"
    rm "$state/after-b"
  fi
done
RUN
chmod +x "$tmpdir/run-batch"
start_stub_coordinator "$state" "$tmpdir/run-batch"
export HOLBUILD_TEST_RETRY_DELAYS=0,0,0,0

build() {
  local name=$1 expected=$2 status=0
  shift 2
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" -j2 build "$@") > "$tmpdir/$name.log" 2>&1 || status=$?
  if [[ $status != "$expected" ]]; then
    echo "$name exited $status, wanted $expected" >&2
    cat "$tmpdir/$name.log" "$tmpdir/worker.log" >&2
    exit 1
  fi
  if [[ -d "$project/.holbuild" && -n $(find "$project/.holbuild" -path '*/obj/*' -type f ! -name "*.deps" -print -quit) ]]; then
    echo "$name materialized compiled files" >&2
    find "$project/.holbuild" -path '*/obj/*' -type f -print >&2
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
}
remote=(--remote-exec "$coordinator" --remote-only --no-materialize)
last_batch() {
  local batch
  batch=$(sed -n 's/^holbuild: remote batch //p' "$tmpdir/$1.log" | tail -1)
  printf '%s\n' "$state/$batch.batch"
}
assert_action() {
  local batch
  batch=$(last_batch "$1")
  if [[ ! -f $batch || -z $(action_field "$batch" "$2" 2) ]]; then
    echo "$1 did not submit $2 in its last batch" >&2
    cat "$tmpdir/$1.log" >&2
    exit 1
  fi
}

write_simple_project "$project" rnm
dep=$tmpdir/dep
write_simple_project "$dep" dep
write_action_theorem "$dep" A bool a_thm 'simp[]'
dep_rev=$(init_git_repo "$dep")
cat >> "$project/holproject.toml" <<TOML

[dependencies.dep]
git = "$dep"
rev = "$dep_rev"
TOML
write_b() {
  write_action_theorem "$project" B A b_thm "$1"
  cat >> "$project/src/BScript.sml" <<'SML'

fun holbuild_extra_outputs (_ : string list) = ()
val () = holbuild_extra_outputs ["result.txt"]
val () = let val out = TextIO.openOut "result.txt"
         in TextIO.output (out, "extra\n"); TextIO.closeOut out end
SML
}
write_b 'ACCEPT_TAC a_thm'
build needs-remote-only 1 --no-materialize BTheory
require_grep 'no-materialize needs --remote-only' "$tmpdir/needs-remote-only.log"

consumer=$project
project=$dep
build weak-a 0 "${remote[@]}" --tactic-timeout 0 ATheory
project=$consumer
a_ac=$(action_field "$(last_batch weak-a)" dep:ATheory 3)
dat_a=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$remote_root/ac/$a_ac")
echo "$remote_root/cas/$dat_a" > "$state/ancestor-blob"
require_grep '^proof-timeout=none$' "$remote_root/ac/$a_ac"
build root-scope 0 "${remote[@]}" --proof-scope root BTheory
assert_action root-scope rnm:BTheory
root_batch=$(last_batch root-scope)
[[ -z $(action_field "$root_batch" dep:ATheory 2) ]]
b_ac=$(action_field "$root_batch" rnm:BTheory 3)
cp "$remote_root/ac/$b_ac" "$state/older-b-ac"
require_grep '^extra$' "$project/src/result.txt"
rm "$project/src/result.txt"
build cached-extra 0 "${remote[@]}" --proof-scope root BTheory
require_grep '^extra$' "$project/src/result.txt"
[[ -n $(find "$project/.holbuild/plan" -type f -print -quit) ]]
[[ -n $(find "$project/.holbuild/resubmit" -type f -print -quit) ]]
[[ ! -d "$HOLBUILD_CACHE/blobs" || -z $(find "$HOLBUILD_CACHE/blobs" -name "$dat_a" -print -quit) ]]

build strict-scope 0 "${remote[@]}" --proof-scope all BTheory
assert_action strict-scope dep:ATheory
require_grep '^proof-timeout=2.5$' "$remote_root/ac/$a_ac"

rm "$remote_root/cas/$dat_a"
build export-miss 0 "${remote[@]}" --proof-scope all BTheory
assert_action export-miss dep:ATheory
[[ -f "$remote_root/ac/$b_ac" && -f "$remote_root/cas/$dat_a" ]]

# The worker drops only A's CAS blob after finishing B. The fast batch
# leaves A unverified until the verdict pass, which resubmits A alone.
echo ancestor > "$state/after-b"
write_b 'ACCEPT_TAC a_thm (* fast edit *)'
build ancestor-miss 0 "${remote[@]}" --proof-scope root BTheory
assert_action ancestor-miss dep:ATheory
require_grep 'did not restore; resubmitting with 1 theories' "$tmpdir/ancestor-miss.log"
[[ -z $(action_field "$(last_batch ancestor-miss)" rnm:BTheory 2) ]]
[[ -f "$remote_root/cas/$dat_a" ]]

for after_b in stale submitted; do
  : > "$control/no-cache-gets"
  echo "$after_b" > "$state/after-b"
  write_b "ACCEPT_TAC a_thm (* $after_b *)"
  expected=0
  [[ $after_b != submitted ]] || expected=75
  build "$after_b" "$expected" "${remote[@]}" --proof-scope root BTheory
  [[ $(grep -c '^holbuild: remote batch ' "$tmpdir/$after_b.log") == 1 ]]
  [[ $(grep -cFx "$(cat "$state/checked-ac")" "$control/no-cache-gets") == 1 ]]
done

write_b 'FAIL_TAC "expected proof failure"'
build proof-failure 1 "${remote[@]}" BTheory
require_grep 'expected proof failure' "$project/.holbuild/logs/current/rnm/BTheory/build.log"

write_b 'ACCEPT_TAC a_thm (* forced and traced *)'
build traced 0 "${remote[@]}" --force --trace-steps BTheory
[[ -s "$project/.holbuild/logs/current/rnm/BTheory/build.log" ]]
require_grep 'proof step trace log:' "$tmpdir/traced.log"

project=$tmpdir/generated
write_simple_project "$project" rnmgen
cat >> "$project/holproject.toml" <<'TOML'

[actions.UseLib]
deps = ["GenTheory"]
TOML
cat > "$project/src/GenScript.sml" <<'SML'
Theory Gen

fun holbuild_extra_outputs (_ : string list) = ()
val () = holbuild_extra_outputs ["GenML.sml"]
val () = let val out = TextIO.openOut "GenML.sml"
         in TextIO.output (out, "structure GenML = struct val x = 42 end\n"); TextIO.closeOut out end
SML
echo 'structure UseLib = struct val y = GenML.x + 1 end' > "$project/src/UseLib.sml"
build generated 0 "${remote[@]}" UseLib
require_grep 'val x = 42' "$project/src/GenML.sml"
