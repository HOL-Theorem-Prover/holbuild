#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/generators.sh
source "$SCRIPT_DIR/../../lib/generators.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# WriterTheory replaces a file that ReaderTheory declares as its input, after
# the build planned with the old one.  The build uses what the readers made of
# the new file, but keeps none of it under their keys, which name the old one.

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"

# build NAME STATUS ARG...: a build in $project, logged as NAME.
build() {
  local name=$1 expected=$2 status=0
  shift 2
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" build "$@") > "$tmpdir/$name.log" 2>&1 || status=$?
  [[ $status -eq $expected ]] ||
    { echo "$name: exit $status, wanted $expected" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
}

key_of() {
  (cd "$project" && "$HOLBUILD_BIN" build --dry-run) > "$tmpdir/plan"
  plan_input_key "$tmpdir/plan" "$1"
}

cached() {
  [[ -e $HOLBUILD_CACHE/actions/$1/manifest || -e $tmpdir/remote/ac/$(exec_action_cache_key "$1") ]]
}

require_not_kept() {
  local theory=$1 key=$2 script=${1%Theory}Script.sml left
  if cached "$key"; then
    echo "$theory is cached under its old key" >&2
    exit 1
  fi
  if grep -qs "$key" "$project/.holbuild/dep/replaced/src/$script.key"; then
    echo "$theory is recorded under its old key" >&2
    exit 1
  fi
  left=$(find "$project/.holbuild/checkpoints" -path "*/$script*" -type f -print -quit)
  [[ -z $left ]] || { echo "kept from the run: $left" >&2; exit 1; }
}

require_seen() {
  [[ $(< "$project/src/seen.txt") == "$1" ]] || { echo "the reader's output is not made from the $1 file" >&2; exit 1; }
}

new_project() {
  project=$tmpdir/$1
  write_simple_project "$project" replaced
  use_case_cache "$tmpdir/cache-$1"
  rm -rf "$tmpdir/remote/ac"
  echo old > "$project/src/data.txt"
}

# write_reader FILE LINE...: ReaderTheory copies FILE to seen.txt, and
# AboveTheory depends on it.
write_reader() {
  local file=$1 reads
  shift
  mapfile -t reads < <(read_input "$file")
  write_generator "$project" Reader seen.txt "$(copy_of "$file")" "${reads[@]}" "$@"
  write_action_theorem "$project" Above Reader above_thm 'simp[]'
}

# build_replaced NAME ARG...: the first build keeps nothing of the readers,
# and the next one stores them under the keys of the new file.
build_replaced() {
  local name=$1 reader above theory
  shift
  reader=$(key_of ReaderTheory) above=$(key_of AboveTheory)
  build "$name" 0 "$@"
  require_seen new
  require_not_kept ReaderTheory "$reader"
  require_not_kept AboveTheory "$above"
  build "$name-again" 0 "$@"
  require_seen new
  for theory in ReaderTheory AboveTheory; do
    cached "$(key_of $theory)" || { echo "$name: the second build did not store $theory" >&2; exit 1; }
  done
}

for jobs in 1 4; do
  new_project "direct-$jobs"
  write_generator "$project" Writer data.txt '"new\n"'
  write_reader data.txt 'open WriterTheory;'
  build_replaced "direct-$jobs" "-j$jobs"
done

# A cached WriterTheory is restored over the old file.
echo old > "$project/src/data.txt"
rm -r "$project/.holbuild/dep/replaced/src/WriterScript.sml.key" "$project/.holbuild/checkpoints"
write_reader data.txt 'open WriterTheory; (* restored *)'
build_replaced restored
require_grep "WriterTheory restored from cache" "$tmpdir/restored.log"

# The same bytes leave the key right.
write_reader data.txt 'open WriterTheory; (* same bytes *)'
rm "$project/.holbuild/dep/replaced/src/WriterScript.sml.key"
build same-bytes 0 --no-cache --force=project
require_seen new
require_file "$project/.holbuild/dep/replaced/src/ReaderScript.sml.key"

new_project link
ln -s data.txt "$project/src/alias.txt"
write_generator "$project" Writer data.txt '"new\n"'
write_reader alias.txt 'open WriterTheory;'
build_replaced link

new_project linked-directory
mkdir "$project/src/real"
mv "$project/src/data.txt" "$project/src/real/"
ln -s real "$project/src/view"
write_generator "$project" Writer real/data.txt '"new\n"'
write_reader view/data.txt 'open WriterTheory;'
build_replaced linked-directory

new_project glob
printf '\n[actions.ReaderTheory]\nextra_deps = ["src/*.txt"]\n' >> "$project/holproject.toml"
write_generator "$project" Writer added.txt '"new\n"'
write_generator "$project" Reader seen.out "$(copy_of added.txt)" 'open WriterTheory;'
write_action_theorem "$project" Above Reader above_thm 'simp[]'
reader=$(key_of ReaderTheory) above=$(key_of AboveTheory)
build glob 0
require_grep new "$project/src/seen.out"
require_not_kept ReaderTheory "$reader"
require_not_kept AboveTheory "$above"

# The scratch file of an install under way, or of one that was killed, is no input.
new_project scratch-file
mkdir "$project/src/data"
echo old > "$project/src/data/one.txt"
write_generator "$project" Writer other.txt '""' \
  "val () = TextIO.closeOut (TextIO.openOut \"$project/src/data/.two.txt.1a-0123456789abcdef-3.tmp\");"
write_generator "$project" Reader seen.txt \
  'let val dir = OS.FileSys.openDir "data" fun names () = case OS.FileSys.readDir dir of NONE => "" | SOME name => name ^ names () in names () before OS.FileSys.closeDir dir end' \
  "$(read_input data)" 'open WriterTheory;'
reader=$(key_of ReaderTheory)
build scratch-file 0
require_seen one.txt
[[ $(key_of ReaderTheory) == "$reader" ]] || { echo "a scratch file changes the reader's key" >&2; exit 1; }

new_project library
cat > "$project/src/DataLib.sml" <<SML
structure DataLib =
struct
  fun holbuild_extra_deps (_ : string list) = ()
  val _ = holbuild_extra_deps ["data.txt"]
  val text = let val f = TextIO.openIn "$project/src/data.txt" in TextIO.inputAll f before TextIO.closeIn f end
end
SML
write_generator "$project" Writer data.txt '"new\n"'
write_generator "$project" Reader seen.txt DataLib.text 'open WriterTheory;'
write_action_theorem "$project" Above Reader above_thm 'simp[]'
library=$project/.holbuild/dep/replaced/src/DataLib.sml.key
build_replaced library
require_file "$library"

new_project impure
printf '\n[actions.BaseTheory]\nimpure = true\n' >> "$project/holproject.toml"
write_action_theorem "$project" Base '' base_thm 'simp[]'
write_generator "$project" Writer data.txt '"new\n"' 'open BaseTheory;'
write_reader data.txt 'open WriterTheory;'
build_replaced impure

# The reader is under way when its input changes: each waits for the other.
await() {
  printf '%s' "val () = let fun wait 0 = raise Fail \"nothing to wait for\" | wait n = if $1 then () else (OS.Process.sleep (Time.fromMilliseconds 20); wait (n - 1)) in wait 3000 end;"
}
set_waits() {
  wait_for_reader=$(await "OS.FileSys.access (\"$project/started\", [])")
  wait_for_new=$(await "OS.FileSys.access (\"$project/settled\", []) orelse $(copy_of "$project/src/data.txt") = \"new\\n\"")
  reader_started="val () = TextIO.closeOut (TextIO.openOut \"$project/started\");"
}

new_project running
set_waits
write_generator "$project" Writer data.txt '"new\n"' "$wait_for_reader"
write_reader data.txt "$reader_started" "$wait_for_new"
build_replaced running -j4 --all-checkpoints

# A reader that fails keeps nothing either: with the old file back, and so the
# old key, no proof that only the new file makes true counts as done.
reader_fails() {
  local name=$1 key
  shift
  key=$(key_of ReaderTheory)
  build "$name" 1 -j4 --all-checkpoints "$@"
  require_grep 'ReaderTheory failed' "$tmpdir/$name.log"
  require_no_grep 'needs_new' "$tmpdir/$name.log"
  require_not_kept ReaderTheory "$key"
  echo old > "$project/content"
  touch "$project/settled"
  build "$name-writer" 0 --force=theory WriterTheory
  require_grep old "$project/src/data.txt"
  [[ $(key_of ReaderTheory) == "$key" ]] || { echo "$name: the old file doesn't give the old key" >&2; exit 1; }
  build "$name-old" 1 -j4 --all-checkpoints "$@"
  require_grep 'needs_new' "$tmpdir/$name-old.log"
}

# write_failing WRITER-LINE READER-LINE: WriterTheory writes what `content` holds.
write_failing() {
  echo new > "$project/content"
  write_generator "$project" Writer data.txt "$(copy_of "$project/content")" "$1"
  write_reader data.txt "$2"
  rm "$project/src/AboveScript.sml"
  sed -i '$d' "$project/src/ReaderScript.sml"
  cat >> "$project/src/ReaderScript.sml" <<SML
val text = $(copy_of data.txt);
Theorem needs_new:
  T
Proof
  if text = "new\n" then simp[] else NO_TAC
QED
Theorem fails:
  F
Proof
  simp[]
QED
val _ = export_theory ();
SML
}

for mode in '' --check-only '--scan-failures 20' --probes-may-follow; do
  read -ra flags <<< "$mode"
  new_project "before$mode"
  write_failing '' 'open WriterTheory;'
  reader_fails "before$mode" "${flags[@]}"
  # A check-only build installs no file of a theory that nothing depends on.
  [[ $mode != --check-only ]] || continue
  new_project "running$mode"
  printf '\n[[generate]]\nname = "notes"\ncommand = ["touch", "src/Notes.sml"]\noutputs = ["src/Notes.sml"]\n' \
    >> "$project/holproject.toml"
  set_waits
  write_failing "$wait_for_reader" "$reader_started $wait_for_new"
  reader_fails "running$mode" "${flags[@]}"
done

# The cached WriterTheory is restored and then refused, since its parent now
# differs, so the file goes from old to new to old.  The reader runs between.
new_project flip
set_waits
echo new > "$project/content"
echo 1 > "$project/stamp"
touch "$project/started"
write_generator "$project" Parent parent.out '""'
sed -i "/^val _ = export_theory/i val _ = save_thm (\"stamp\", REFL (stringSyntax.fromMLstring ($(copy_of "$project/stamp"))));" \
  "$project/src/ParentScript.sml"
write_generator "$project" Writer data.txt "$(copy_of "$project/content")" 'open ParentTheory;' "$wait_for_reader"
write_generator "$project" Gate gate.out '""' "$wait_for_new"
write_reader data.txt 'open GateTheory;' "$reader_started"
build flip-first 0 WriterTheory
echo 2 > "$project/stamp"
build flip-parent 0 --force=theory ParentTheory
echo old > "$project/content"
echo old > "$project/src/data.txt"
rm "$project/started"
reader=$(key_of ReaderTheory)
build flip 0 -j4
require_seen new
require_grep old "$project/src/data.txt"
require_not_kept ReaderTheory "$reader"
build flip-again 0 -j4
require_seen old

# ReaderTheory waits for a second remote batch, and WriterTheory is restored
# before that one goes out: its spec would name the old file's key with the
# new file.  It is built here instead.
new_project batches
state=$tmpdir/coordinator
mkdir -p "$state" "$tmpdir/worker"
link_hol_toolchain_cache "$tmpdir/worker-cache"
cat > "$tmpdir/run-batch" <<SH
#!/usr/bin/env bash
set -euo pipefail
source "$SCRIPT_DIR/../../lib/remote_exec.sh"
mapfile -t blobs < <(inline_blob_args "\$1")
cd "$tmpdir/worker"
awk '\$1 == "action" { print \$2, \$4 }' "\$1" | while read -r key spec; do
  HOLBUILD_CACHE="$tmpdir/worker-cache" "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "\$spec" \
    --cache-limit-gb 1000 --result "$state/result-\$key" "\${blobs[@]}" >> "$tmpdir/worker.log" 2>&1
done
SH
chmod +x "$tmpdir/run-batch"
start_stub_coordinator "$state" "$tmpdir/run-batch"
write_action_theorem "$project" Below bool below_thm 'simp[]'
write_action_theorem "$project" Middle Below middle_thm 'simp[]'
write_generator "$project" Writer data.txt '"new\n"'
write_reader data.txt 'open WriterTheory MiddleTheory;'
build batches-first 0
write_action_theorem "$project" Below bool below_thm 'simp[] (* edited *)'
write_reader data.txt 'open WriterTheory MiddleTheory; (* edited *)'
echo old > "$project/src/data.txt"
rm -r "$project/.holbuild/dep/replaced/src/WriterScript.sml.key" "$project/.holbuild/checkpoints"
reader=$(key_of ReaderTheory)
build batches 0 --remote-exec "$coordinator"
require_grep 'extra input files changed since the build was planned: ReaderTheory' "$tmpdir/batches.log"
require_seen new
require_not_kept ReaderTheory "$reader"

# AboveTheory's spec names ReaderTheory's entry, not the file that replaced its
# input, so it can still go out.
new_project batches-above
write_action_theorem "$project" Below bool below_thm 'simp[]'
write_action_theorem "$project" Middle Below middle_thm 'simp[]'
write_generator "$project" Writer data.txt '"new\n"'
write_reader data.txt
write_action_theorem "$project" Above 'Reader Writer Middle' above_thm 'simp[]'
build batches-above-first 0
echo old > "$project/src/data.txt"
build batches-above-reader 0 ReaderTheory
write_action_theorem "$project" Below bool below_thm 'simp[] (* edited *)'
write_action_theorem "$project" Above 'Reader Writer Middle' above_thm 'simp[] (* edited *)'
rm "$project/.holbuild/dep/replaced/src/WriterScript.sml.key"
above=$(key_of AboveTheory)
build batches-above 0 --remote-exec "$coordinator" --remote-only
require_grep new "$project/src/data.txt"
require_seen old
require_file "$state/result-$above"
