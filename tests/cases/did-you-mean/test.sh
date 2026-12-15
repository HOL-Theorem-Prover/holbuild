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

(
  cd "$HOLBUILD_ROOT"
  "${HOLBUILD_POLY:-poly}" -q --error-exit <<'SML'
use "sml/core/suggest.sml";
val did_you_mean = HolbuildSuggest.did_you_mean;
fun expect name candidates expected =
  if did_you_mean name candidates = expected then () else raise Fail name;
val () = expect "fooThm" ["fpoThm", "fooThn", "faoThm", "foxThm", "fooThm"]
  "\ndid you mean faoThm, fooThn, foxThm?";
val () = expect "abcdefgh" ["abcdefaa", "abcdefgz", "abcdxxxx"]
  "\ndid you mean abcdefgz, abcdefaa?";
val () = expect "length_append" ["LENGTH_APPEND", "length_appendx"]
  "\ndid you mean LENGTH_APPEND, length_appendx?";
val () = expect "zzzzzz" ["build", "buildhol", "run"] "";
SML

  status=0
  "${HOLBUILD_POLY:-poly}" -q --error-exit > "$tmpdir/private.log" 2>&1 <<'SML' || status=$?
use "sml/core/suggest.sml";
val _ = HolbuildSuggest.nearest;
SML
  test "$status" -eq 1
  require_grep 'Value or constructor [(]nearest[)] has not been declared in structure HolbuildSuggest' "$tmpdir/private.log"
)

project=$tmpdir/project
write_simple_project "$project" did-you-mean
cat >> "$project/holproject.toml" <<'TOML'

[[heap]]
name = "main"
output = ".holbuild/heap/main.save"
objects = ["AlphaTheory"]

[[executable]]
name = "runtests"
output = "runtests.exe"
objects = ["runtests"]
TOML
for name in Alpha Alphb Gamma; do
  cat > "$project/src/${name}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "$name";
Theorem truth_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
Definition count_down_def:
  count_down n = if n = 0 then 0 else count_down (n - 1)
Termination
  WF_REL_TAC \`measure I\` >> simp[]
End
val _ = export_theory();
SML
done

expect_failure() {
  local name=$1
  shift
  if (cd "$project" && "$HOLBUILD_BIN" "$@") > "$tmpdir/$name.log" 2>&1; then
    echo "holbuild $* unexpectedly succeeded" >&2
    exit 1
  fi
}

expect_failure near GammaTheroy
require_grep "^holbuild: unknown build target: GammaTheroy$" "$tmpdir/near.log"
require_grep "^did you mean GammaTheory?$" "$tmpdir/near.log"

expect_failure tie AlphcTheory
require_grep "^did you mean AlphaTheory, AlphbTheory?$" "$tmpdir/tie.log"

expect_failure far Zebra
require_grep "^holbuild: unknown build target: Zebra$" "$tmpdir/far.log"
if grep -q "did you mean" "$tmpdir/far.log"; then
  echo "far miss got a suggestion" >&2
  exit 1
fi

# A mistyped command falls through to build as a target.
expect_failure command biuld
require_grep "^holbuild: unknown build target: biuld$" "$tmpdir/command.log"
require_grep "^did you mean build?$" "$tmpdir/command.log"

expect_failure command-help biuld --help
require_grep "^holbuild: unknown command: biuld$" "$tmpdir/command-help.log"
require_grep "^did you mean build?$" "$tmpdir/command-help.log"

expect_failure cache cache gcc
require_grep "^did you mean gc?$" "$tmpdir/cache.log"

expect_failure heap heap mian
require_grep "^holbuild: unknown heap target: mian$" "$tmpdir/heap.log"
require_grep "^did you mean main?$" "$tmpdir/heap.log"

# Only names of the command's own kind are suggested.
expect_failure executable executable runtest
require_grep "^holbuild: unknown executable target: runtest$" "$tmpdir/executable.log"
require_grep "^did you mean runtests?$" "$tmpdir/executable.log"
expect_failure heap-kind heap runtest
require_grep "^holbuild: unknown heap target: runtest$" "$tmpdir/heap-kind.log"
if grep -q "did you mean" "$tmpdir/heap-kind.log"; then
  echo "heap suggested an executable" >&2
  exit 1
fi

expect_failure plan-theory execution-plan GamaTheory:truth_thm
require_grep "^holbuild: theory not found for execution-plan: GamaTheory$" "$tmpdir/plan-theory.log"
require_grep "^did you mean GammaTheory?$" "$tmpdir/plan-theory.log"

expect_failure plan-theorem execution-plan GammaTheory:truth_thn
require_grep "^holbuild: proof unit not found for execution-plan: GammaTheory:truth_thn$" "$tmpdir/plan-theorem.log"
require_grep "^did you mean truth_thm?$" "$tmpdir/plan-theorem.log"

expect_failure plan-termination execution-plan GammaTheory:count_dwn_def
require_grep "^did you mean count_down_def?$" "$tmpdir/plan-termination.log"

expect_failure explicit-theorem execution-plan GammaTheory:theorem:truth_thn
require_grep "^holbuild: proof unit not found for execution-plan: GammaTheory:theorem:truth_thn$" "$tmpdir/explicit-theorem.log"
require_grep "^did you mean truth_thm?$" "$tmpdir/explicit-theorem.log"
expect_failure explicit-termination execution-plan GammaTheory:termination:count_dwn_def
require_grep "^holbuild: proof unit not found for execution-plan: GammaTheory:termination:count_dwn_def$" "$tmpdir/explicit-termination.log"
require_grep "^did you mean count_down_def?$" "$tmpdir/explicit-termination.log"

# An explicit kind neither selects nor suggests a proof of the other kind.
for name in count_down_def count_dwn_def; do
  expect_failure wrong-theorem-kind execution-plan "GammaTheory:theorem:$name"
  require_grep "^holbuild: proof unit not found for execution-plan:" "$tmpdir/wrong-theorem-kind.log"
  if grep -q "did you mean" "$tmpdir/wrong-theorem-kind.log"; then
    echo "explicit theorem selector suggested a termination proof" >&2
    exit 1
  fi
done
for name in truth_thm truth_thn; do
  expect_failure wrong-termination-kind execution-plan "GammaTheory:termination:$name"
  require_grep "^holbuild: proof unit not found for execution-plan:" "$tmpdir/wrong-termination-kind.log"
  if grep -q "did you mean" "$tmpdir/wrong-termination-kind.log"; then
    echo "explicit termination selector suggested a theorem" >&2
    exit 1
  fi
done
