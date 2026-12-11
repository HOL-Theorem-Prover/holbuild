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
  for dir in obj dep; do
    if [[ -d "$P/.holbuild/$dir" ]]; then cp -R "$P/.holbuild/$dir" "$out/$dir"; fi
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

project symlink
module src/A.sml A
ln -s "$P" "$TMP/symlink-link"
compare symlinked-source-dir . --source-dir "$TMP/symlink-link"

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
REFUSABLE=1 compare signature-by-path . src/Foo.sml
REFUSABLE=1 compare signature-by-name . Foo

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

echo "refused by NEW: $refused"
exit "$failed"
