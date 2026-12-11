#!/usr/bin/env bash
# Runs the same builds with two holbuild binaries, each with its own cold
# cache, and compares exit status, stdout, stderr, key dumps (portable and
# real toolchain key) and what each writes under .holbuild. A case passes
# when both match, or, for a case marked REFUSABLE=1, when NEW refuses it as
# not supported by this build yet; once NEW supports it, drop the mark.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export HOLBUILD_ROOT="$ROOT"
export HOLBUILD_TEST_GLOBAL_CACHE="${HOLBUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/holbuild}"
unset HOLBUILD_CACHE
# Both sides build cold: neither reads from nor publishes to a remote cache or
# exec service configured in the machine's environment.
for remote_var in $(compgen -e HOLBUILD_REMOTE_); do
  unset "$remote_var"
done

# shellcheck source=lib.sh
source "$ROOT/tests/lib.sh"

if [[ $# -ne 2 ]]; then
  echo "usage: tests/differential.sh BASE_HOLBUILD NEW_HOLBUILD" >&2
  exit 2
fi
BASE_BIN=$(realpath "$1")
NEW_BIN=$(realpath "$2")
TMP=$(make_temp_dir)
trap 'cleanup_temp_dir "$TMP"' EXIT
UNSUPPORTED="not supported by this build yet"
failed=0
refused=0

# project NAME [BUILD-SECTION]: a fresh project, its sources under src/.
project() {
  P="$TMP/projects/$1"
  mkdir -p "$P/src"
  { write_schema2_prelude; printf '[project]\nname = "%s"\n\n%s\n' "$1" "${2:-[build]
members = [\"src\"]}"; } > "$P/holproject.toml"
}

module() { # FILE NAME [BODY]
  mkdir -p "$(dirname "$P/$1")"
  printf 'structure %s = struct %s end\n' "$2" "${3:-val x = 1}" > "$P/$1"
}

# run SIDE BIN OUT [SUBDIR] [ARGS...]: builds in place, keeping .holbuild.
run() {
  local side=$1 bin=$2 out=$3 sub=$4
  shift 4
  mkdir -p "$out"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$P/$sub" || exit
    HOLBUILD_DUMP_KEYS="$out/portable.keys" HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY=golden-toolchain-v1 \
      "$bin" -j1 "$@" > "$out/stdout" 2> "$out/stderr"
    echo "exit=$?" > "$out/status"
  )
  sed -i -E 's/finished in [0-9.]+s/finished/; s/"elapsed_ms":[0-9]+/"elapsed_ms":0/; s/elapsed=[0-9.]+s/elapsed=0s/' "$out/stdout"
  sed -i -e "s|$P|PROJECT|g" -e "s|$TMP/cache-$side|CACHE|g" "$out/stdout" "$out/stderr"
  for dir in obj dep generate; do
    if [[ -d "$P/.holbuild/$dir" ]]; then cp -R "$P/.holbuild/$dir" "$out/$dir"; fi
    for package in "$P/.holbuild/packages/"*; do
      if [[ -d "$package/$dir" ]]; then
        local dest="$out/packages/${package##*/}"
        mkdir -p "$dest"
        cp -R "$package/$dir" "$dest/$dir"
      fi
    done
  done
}

verdict() { # NAME BASE-OUT NEW-OUT
  if diff -r -u "$2" "$3" > "$TMP/$1.diff"; then
    echo "ok          $1"
  elif [[ ${REFUSABLE:-} == 1 && $(cat "$3/status") != exit=0 ]] && grep -q "$UNSUPPORTED" "$3/stderr"; then
    echo "refused     $1: $(tail -n 1 "$3/stderr")"
    refused=$((refused + 1))
  else
    echo "DIFFERENT   $1"
    head -n 60 "$TMP/$1.diff"
    failed=1
  fi
}

# compare NAME [SUBDIR] [ARGS...]: one build from clean on each side.
compare() {
  local name=$1 sub=${2:-.}
  shift 2 || shift $#
  local out="$TMP/out/$name"
  rm -rf "$P/.holbuild"
  run base "$BASE_BIN" "$out/base" "$sub" build "$@"
  if [[ $(cat "$out/base/status") == exit=0 ]]; then
    (use_case_cache "$TMP/cache-base"; cd "$P/$sub" && HOLBUILD_DUMP_KEYS="$out/base/real.keys" "$BASE_BIN" -j1 build "$@" > /dev/null 2>&1)
  fi
  rm -rf "$P/.holbuild"
  run new "$NEW_BIN" "$out/new" "$sub" build "$@"
  if [[ $(cat "$out/new/status") == exit=0 ]]; then
    (use_case_cache "$TMP/cache-new"; cd "$P/$sub" && HOLBUILD_DUMP_KEYS="$out/new/real.keys" "$NEW_BIN" -j1 build "$@" > /dev/null 2>&1)
  fi
  verdict "$name" "$out/base" "$out/new"
}

# Commands with no build to repeat.
compare_cli() {
  local name=$1
  shift
  local out="$TMP/out/$name"
  run base "$BASE_BIN" "$out/base" . "$@"
  run new "$NEW_BIN" "$out/new" . "$@"
  verdict "$name" "$out/base" "$out/new"
}

project cli
module src/A.sml A
compare_cli mistyped-command-help biuld --help
compare_cli watch-dry-run build --watch --dry-run
compare_cli watch-repl-on-failure build --watch --repl-on-failure
compare_cli watch-json --json build --watch
compare_cli archive-modes export --closure --sources-only -o out.hbx
compare_cli archive-import-usage import
compare_cli check-selector check --fingerprint MissingTheory:theorem
compare_cli execution-plan-usage execution-plan
compare_cli artifact-image-usage heap
compare_cli mistyped-cache-command cache gcc
compare_cli cached-buildhol buildhol
printf 'val _ = print "session ok\\n";\n' > "$P/session.sml"
compare_cli run-script run session.sml

project plan-inspection
cat > "$P/src/PlanScript.sml" <<'SML'
Theory Plan
Ancestors bool
Theorem truth_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
compare_cli execution-plan-proof execution-plan PlanTheory:truth_thm
compare_cli execution-plan-name execution-plan PlanTheory:theorem:truth_thn


project plain-sml
module src/A.sml A
module src/sub/B.sml B 'val y = A.x + 1'
module src/C.sml C 'open listTheory val z = B.y'
printf 'val _ = load "bossLib";\nstructure D = struct val t = boolLib.TRUTH val c = C.z end\n' > "$P/src/D.sml"
compare plain-sml
compare plain-sml-targets . D sub/B.sml
compare plain-sml-dry-run . --dry-run D
compare plain-sml-json . --json D
HOLBUILD_STATUS=1 COLUMNS=120 compare plain-sml-status . D
compare plain-sml-path-from-subdir src ../src/C.sml

project order
module src/a/M1.sml M1
module src/a-b/M2.sml M2 'val x = M1.x'
module src/a/c/M3.sml M3
module src/B/M4.sml M4 'val x = M3.x'
module src/aM5.sml aM5
module src/Zm.sml Zm
printf 'val _ = load "bossLib";\nval _ = load "M3";\nstructure Top = struct open listTheory boolLib val v = M1.x + M2.x + M3.x + M4.x + aM5.x + Zm.x val t = pairTheory.PAIR val u = Lib.I end\n' > "$P/src/Top.sml"
compare order
compare order-targets . Top M2
compare unknown-target . Tpo

project default-members '[build]'
module A.sml A
module sub/B.sml B 'val y = A.x'
compare default-members

project roots '[build]
members = ["src"]
roots = ["src/A"]'
module src/A.sml A
module src/Z.sml Z
compare roots
compare roots-from-subdir src

project grouped-roots '[build]
members = ["src"]
roots = ["@libs"]
root_groups = ["other"]

[build.groups.libs]
include = ["src/lib"]
exclude_globs = ["*Ignored.sml"]

[build.groups.other]
include_globs = ["src/Other.sml"]'
module src/lib/Foo.sml Foo
module src/lib/Ignored.sml Ignored
module src/Other.sml Other
module src/NotRoot.sml NotRoot
compare grouped-roots
compare group-target . @libs
compare unknown-group . @missing

project root-with-a-dot '[build]
members = ["src"]
roots = ["src/Mod.v2"]'
module src/Mod.sml Mod
compare root-with-a-dot

project missing-member '[build]
members = ["src", "nosuch"]'
module src/A.sml A
compare missing-member

project exclude-glob '[build]
members = ["src"]
exclude = ["src/*Old.sml"]'
module src/A.sml A
module src/AOld.sml AOld
compare exclude-glob

for case in trailing-slash:src/old/ dot-component:./src/old; do
  project exclude-spelling '[build]
members = ["src"]
exclude = ["'"${case#*:}"'"]'
  module src/A.sml A
  module src/old/O.sml O
  compare "exclude-${case%%:*}"
done

project hol
module src/A.sml A
compare named-hol

project local-config
module src/A.sml A
module src/Skip.sml Skip
printf '[build]\nexclude = ["src/Skip.sml"]\n' > "$P/.holconfig.toml"
compare local-config

project remote-cache-local-config
module src/A.sml A
cat > "$P/.holconfig.toml" <<'TOML'
[remote_cache]
url = "http://127.0.0.1:9"
curl_config = "not-read-offline.conf"
[gc]
auto = false
cache_gb = 2
project_builds = 5
TOML
compare offline-project-cache-config . --offline

for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  run "$side" "$bin" "$TMP/out/offline-explicit-cache/$side" . \
    --offline --remote-cache http://127.0.0.1:9 build
done
verdict offline-explicit-cache "$TMP/out/offline-explicit-cache/base" "$TMP/out/offline-explicit-cache/new"

project symlink
module src/A.sml A
ln -s "$P" "$TMP/symlink-link"
compare symlinked-source-dir . --source-dir "$TMP/symlink-link"

project original-directory
module src/A.sml A
mkdir "$P/other"
printf '[invalid]\n' > "$P/other/holbuild.toml"
(
  export HOLBUILD_ORIG_CWD="$P"
  compare original-directory other A
)

project cycle
module src/A.sml A 'val x = B.y'
module src/B.sml B 'val y = A.x'
compare cycle

project unresolved
printf 'val _ = load "NoSuchLib";\nstructure A = struct val x = 1 end\n' > "$P/src/A.sml"
compare unresolved-load
module src/A.sml A 'val x = nosuchTheory.foo'
compare unknown-theory-mention

project signature
printf 'signature Foo = sig val x : int end\n' > "$P/src/Foo.sig"
module src/Foo.sml Foo
compare signature-by-path . src/Foo.sml
compare signature-by-name . Foo
compare signature-file . src/Foo.sig
module src/A.sml A 'val x = Foo.x'
module src/Z.sml Z
module src/Consumer.sml Consumer 'open listTheory val x = Foo.x + A.x + Z.x'
compare signature-load-order . Consumer

project split-signature
mkdir -p "$P/src/a" "$P/src/z"
printf 'signature Foo = sig type t = A.t end\n' > "$P/src/a/Foo.sig"
module src/a/A.sml A 'type t = int'
module src/z/Foo.sml Foo 'type t = int val x = 1'
module src/a/Consumer.sml Consumer 'open listTheory val x = Foo.x + Z.x'
module src/z/Z.sml Z
compare split-signature-load-order . Consumer

project checkout-and-shim
dep_repo="$TMP/dep-repo"
mkdir -p "$dep_repo"/src "$dep_repo"/extra
printf '[project]\nname = "dep"\n[build]\nmembers = ["src"]\n' > "$dep_repo/holproject.toml"
printf 'structure Dependency = struct val x = 1 end\n' > "$dep_repo/src/Dependency.sml"
printf 'structure Extra = struct val x = Dependency.x + 1 end\n' > "$dep_repo/extra/Extra.sml"
dep_rev=$(init_git_repo "$dep_repo")
cat >> "$P/holproject.toml" <<TOML

[dependencies.dep]
git = "$dep_repo"
rev = "$dep_rev"

[dependencies.extra]
from = "dep"
path = "extra"
manifest = "extra.toml"
TOML
printf '[project]\nname = "extra"\n' > "$P/extra.toml"
module src/Consumer.sml Consumer 'val x = Extra.x'
compare checkout-and-shim . Consumer
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  run "$side" "$bin" "$TMP/out/dependency-context/$side" . context
done
verdict dependency-context "$TMP/out/dependency-context/base" "$TMP/out/dependency-context/new"

cat > "$P/.holconfig.toml" <<'TOML'
[overrides.dep]
path = "${DIFFERENTIAL_DEP}"
TOML
export DIFFERENTIAL_DEP="$dep_repo"
compare checkout-override . Consumer
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  run "$side" "$bin" "$TMP/out/override-context/$side" . context
done
verdict override-context "$TMP/out/override-context/base" "$TMP/out/override-context/new"
unset DIFFERENTIAL_DEP

project generator-and-action-inputs
module src/A.sml A
cat > "$P/mk-module" <<'SH'
#!/bin/sh
set -eu
printf 'structure Generated = struct val x = 1 end\n' > "src/$1.sml"
SH
printf 'declared library input\n' > "$P/scratch.txt"
cat >> "$P/holproject.toml" <<'TOML'

[generate_templates.module]
command = ["sh", "mk-module", "{file}"]
inputs = ["mk-module"]
outputs = ["./src/{file}.sml"]

[[generate]]
name = "create"
template = "module"
files = ["Generated"]

[[generate]]
name = "data"
command = ["sh", "-c", "printf fixture > data/generated/data.txt"]
outputs = ["data/generated/data.txt"]

[actions.Consumer]
deps = ["A"]
loads = ["bossLib"]
extra_inputs = ["scratch.txt", "data/generated"]
TOML
module src/Consumer.sml Consumer 'val x = Generated.x'
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  rm -rf "$P/data"
  rm -f "$P/src/Generated.sml"
  run "$side" "$bin" "$TMP/out/generator-and-action-inputs/$side/first" . build Consumer
  run "$side" "$bin" "$TMP/out/generator-and-action-inputs/$side/repeat" . build Consumer
done
verdict generator-and-action-inputs "$TMP/out/generator-and-action-inputs/base" "$TMP/out/generator-and-action-inputs/new"

project invalid-generator-template
cat >> "$P/holproject.toml" <<'TOML'

[generate_templates.bad]
command = "not-an-array"
TOML
compare invalid-generator-template

theory_chain() {
  project "$1" '[build]
members = ["src"]
roots = ["src/LeafScript.sml"]'
  module src/Helper.sml Helper 'val marker = true'
  write_action_theorem "$P" Stem "bool" stem "simp[]"
  cat > "$P/src/LeafScript.sml" <<'SML'
Theory Leaf
Ancestors Stem
Libs Helper

Theorem leaf:
  T
Proof
  if Helper.marker then ACCEPT_TAC StemTheory.stem else NO_TAC
QED
SML
}
theory_chain theory-chain-plain
compare theory-chain-plain . --skip-checkpoints --skip-proof-steps
theory_chain theory-chain-proof-ir
compare theory-chain-proof-ir . --skip-checkpoints

project overlay-input-dep
overlay_repo="$P"
write_action_theorem "$P" Writer "" writer "simp[]"
cat >> "$P/src/WriterScript.sml" <<'SML'
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["generated/value.txt", "Generated.sml"]
fun write path text =
  let val out = TextIO.openOut path in TextIO.output (out, text); TextIO.closeOut out end
val _ = write "generated/value.txt" "generated input"
val _ = write "Generated.sml" "structure Generated = struct end"
SML
write_action_theorem "$P" Reader "" reader "simp[]"
cat >> "$P/src/ReaderScript.sml" <<'SML'
fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["generated"]
val _ = let val input = TextIO.openIn "generated/value.txt"
            val text = TextIO.inputAll input before TextIO.closeIn input
        in if text = "generated input" then () else raise Fail text end
SML
printf '\n[actions.ReaderTheory]\ndeps = ["WriterTheory"]\n' >> "$P/holproject.toml"
overlay_rev=$(init_git_repo "$overlay_repo")
project theory-dependency-input-overlay
printf '\n[dependencies.overlay-input-dep]\ngit = "%s"\nrev = "%s"\n' \
  "$overlay_repo" "$overlay_rev" >> "$P/holproject.toml"
write_action_theorem "$P" Overlay "Reader" overlay "ACCEPT_TAC ReaderTheory.reader"
compare theory-dependency-input-overlay . --skip-checkpoints OverlayTheory

# Both runs use the same source and per-side cache. Each starts without outputs.
project theory-cache
write_action_theorem "$P" Cached "" cached "ACCEPT_TAC TRUTH"
compare theory-cache-publish . --skip-checkpoints
compare theory-cache-restore . --skip-checkpoints
compare theory-cache-disabled . --skip-checkpoints --no-cache
compare theory-cache-force . --skip-checkpoints --force
theory_chain theory-manifest-timeouts
cat >> "$P/holproject.toml" <<'TOML'
tactic_timeout = 4.0

[build.root_tactic_timeouts]
"src/LeafScript.sml" = 1.5

[build.theory_tactic_timeouts]
StemTheory = 0.6
TOML
compare theory-manifest-timeouts . --skip-checkpoints --no-cache
compare theory-cli-timeout-override . --skip-checkpoints --no-cache --tactic-timeout 2

theory_chain theory-check-only
compare theory-check-only . --check-only LeafTheory
compare_cli theory-check-only-hashes build --check-only --emit-output-hashes LeafTheory
compare_cli theory-check-only-repl build --check-only --repl-on-failure LeafTheory

project theory-local-operands
printf 'scratch input\n' > "$P/first.txt"
printf 'scratch again\n' > "$P/second.txt"
cat > "$P/src/OperandScript.sml" <<'SML'
Theory Operand
Ancestors bool

val SOME tools = OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR";
val true = OS.FileSys.isDir tools;
val SOME scratch = OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT";
val [first, second] = String.fields (fn c => c = #":") scratch;
val true = List.all (fn file => OS.FileSys.access (file, [OS.FileSys.A_READ])) [first, second];

Theorem operand:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
compare theory-local-operands . --tool-cache operand-cache --scratch-input "$P/first.txt" --scratch-input "$P/second.txt"
compare_cli theory-local-bad-tool-cache build --tool-cache ../bad OperandTheory
compare_cli theory-local-missing-scratch build --scratch-input "$P/missing.txt" OperandTheory

project theory-static-error
write_action_theorem "$P" Fail "" fails "unknown_tactic"
compare theory-static-error . --skip-checkpoints

project command-word
module src/A.sml A
module src/check.sml check
compare target-named-like-a-command . check

# Query completion without running a build or fetching HOL.
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  out="$TMP/out/complete/$side"
  mkdir -p "$out"
  (cd "$P" && "$bin" __complete build "") > "$out/stdout" 2> "$out/stderr"
  echo "exit=$?" > "$out/status"
done
verdict complete "$TMP/out/complete/base" "$TMP/out/complete/new"

# up to date: one project built in place step by step on each side.
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$TMP/projects/up-to-date"
  project up-to-date
  module src/A.sml A
  module src/B.sml B 'val y = A.x'
  step() { run "$side" "$bin" "$TMP/out/up-to-date/$side/$1" . build; }
  step 1-first
  step 2-again
  rm "$P/.holbuild/obj/src/.hol/objs/A.ui"
  step 3-without-hol-objs-ui
  rm "$P/.holbuild/obj/src/A.ui"
  step 4-without-ui
  echo junk >> "$P/.holbuild/obj/src/.hol/objs/B.uo"
  step 5-tampered-hol-objs-uo
  module src/A.sml A 'val x = 2'
  step 6-edited
  rm "$P/src/B.sml"
  step 7-removed
done
verdict up-to-date "$TMP/out/up-to-date/base" "$TMP/out/up-to-date/new"

theory_chain record-incremental
for side in base new; do
  out="$TMP/out/record-incremental/$side"
  mkdir -p "$out"
  bin=$BASE_BIN
  [[ $side == base ]] || bin=$NEW_BIN
  build_log="$out/build-log"
  original="$TMP/record-incremental-LeafScript.sml"
  cp "$P/src/LeafScript.sml" "$original"
  rm -rf "$P/.holbuild"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$P" || exit
    unset HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY
    export HOLBUILD_PLAN_RECORD=check HOLBUILD_DUMP_KEYS="$out/live.keys"
    sleep 1.1
    "$bin" -j1 --verbose build LeafTheory > "$build_log" 2>&1 || exit
    cp "$HOLBUILD_DUMP_KEYS" "$out/initial.keys"
    printf '\nval _ = save_thm ("record_edit", TRUTH);\n' >> src/LeafScript.sml
    sleep 1.1
    "$bin" -j1 --verbose build LeafTheory > "$build_log" 2>&1 || exit
    grep '^holbuild: plan: from record (1 files rehashed, 1 keys changed)' "$build_log" > "$out/reuse"
    mv "$HOLBUILD_DUMP_KEYS" "$out/edited.keys"
    ! cmp -s "$out/initial.keys" "$out/edited.keys"
  )
  status=$?
  mv "$original" "$P/src/LeafScript.sml"
  if [[ $status != 0 ]]; then
    cat "$build_log"
    failed=1
  fi
  rm -f "$build_log"
done
verdict record-incremental "$TMP/out/record-incremental/base" "$TMP/out/record-incremental/new"

echo "refused by NEW: $refused"
exit "$failed"
