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

dep=$tmpdir/dep
project=$tmpdir/project
write_simple_project "$dep" dep
cat > "$dep/src/BaseScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Base";
val _ = new_constant ("magic", ``:bool``);
val magic_ax = new_axiom ("magic_ax", ``magic``);
val _ = export_theory();
SML
cat > "$dep/src/depShellLib.sml" <<'SML'
structure depShellLib = struct
fun run cmd = OS.Process.system cmd
end
SML
dep_rev=$(init_git_repo "$dep")

write_simple_project "$project" consumer
cat >> "$project/holproject.toml" <<TOML

[dependencies.dep]
git = "$dep"
rev = "$dep_rev"
TOML
cat > "$project/src/CleanScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Clean";
Theorem clean_thm:
  T
Proof
  simp[]
QED
val _ = export_theory();
SML
cat > "$project/src/CheatScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Cheat";
Theorem fine_thm:
  T
Proof
  simp[]
QED
Theorem cheated_thm:
  F
Proof
  cheat
QED
val _ = export_theory();
SML
cat > "$project/src/HypothesesScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Hypotheses";
val _ = save_thm ("assumed_thm",
  CONJ (ASSUME ``aa:bool``) (CONJ (ASSUME ``za:bool``) (CONJ (ASSUME ``zb:bool``) (ASSUME ``z:bool``))));
val _ = save_thm ("clean_thm", TRUTH);
val _ = export_theory();
SML
cat > "$project/src/UsesScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open BaseTheory;
val _ = new_theory "Uses";
Theorem uses_thm:
  magic
Proof
  ACCEPT_TAC magic_ax
QED
val _ = export_theory();
SML

cat > "$project/src/FpScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fp";
Definition flip_def:
  flip b = ~b
End
Theorem lam_x:
  (\\x:bool. x) = (\\x. x)
Proof
  simp[]
QED
Theorem lam_y:
  (\\y:bool. y) = (\\y. y)
Proof
  simp[]
QED
Theorem lam_neg:
  (\\x:bool. ~x) = (\\x. ~x)
Proof
  simp[]
QED
val _ =
  let val out = TextIO.openOut "$tmpdir/term-fingerprint.txt"
  in
    TextIO.output (out, HolbuildFingerprint.term \`\`(\\z:bool. z) = (\\z. z)\`\` ^ "\\n");
    TextIO.closeOut out
  end;
val _ = export_theory();
SML
cat > "$project/src/BypassScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Bypass";
(* RunCall.unsafeCast in a comment is not a use. *)
val _ = "PolyML.compiler in a string is not one either";
val forge = Thm.disk_thm;
val _ = export_theory();
SML

# Expects the check of $1 and any selectors after $2 to exit with status $2.
run_check() {
  local expected=$2 status
  local selectors=("$1" "${@:3}")
  local label=${selectors[*]}
  log=$tmpdir/check-${label//:/-}.log
  timing=$log.timing
  : > "$timing"
  set +e
  (cd "$project" && HOLBUILD_TIMING_LOG="$timing" "$HOLBUILD_BIN" check "${selectors[@]}") > "$log" 2>&1
  status=$?
  set -e
  if [[ $status -ne $expected ]]; then
    echo "check ${selectors[*]} exited $status, expected $expected" >&2
    cat "$log" >&2
    exit 1
  fi
}

# HOL's own axioms (bool's ETA_AX, SELECT_AX, ...) are not findings.
run_check CleanTheory 0
require_grep "CleanTheory built" "$log"
require_grep "^CleanTheory: clean (1 theorem)$" "$log"
require_no_grep "axiom" "$log"

# HOL theories built from sources remain valid check selectors.
run_check sortingTheory 0
require_grep '^sortingTheory: clean (' "$log"
grep '^sortingTheory[.:]' "$log" > "$tmpdir/sorting.reports"
run_check --with-fingerprints 0 sortingTheory
grep '^sortingTheory[.:]' "$log" > "$log.reports"
diff -u "$tmpdir/sorting.reports" "$log.reports"

run_check CheatTheory 1
require_grep "^CheatTheory.cheated_thm: cheat$" "$log"
require_grep "^CheatTheory: 1 finding$" "$log"
require_no_grep "fine_thm" "$log"

run_check CheatTheory:fine_thm 0
require_grep "^CheatTheory.fine_thm: clean (1 theorem)$" "$log"

run_check CheatTheory:cheated_thm 1
require_grep "^CheatTheory.cheated_thm: cheat$" "$log"

# A stored assumption has no oracle tag, but still has an undischarged hypothesis.
run_check HypothesesTheory 1
require_grep "^HypothesesTheory.assumed_thm: undischarged hypotheses$" "$log"
require_grep "^HypothesesTheory: 1 finding$" "$log"
require_no_grep "^HypothesesTheory.clean_thm:" "$log"

run_check HypothesesTheory:assumed_thm 1
require_grep "^HypothesesTheory.assumed_thm: undischarged hypotheses$" "$log"
require_grep "^HypothesesTheory.assumed_thm: 1 finding$" "$log"

run_check HypothesesTheory:clean_thm 0
require_grep "^HypothesesTheory.clean_thm: clean (1 theorem)$" "$log"
require_no_grep "undischarged hypotheses" "$log"

# Theorems loaded from disk do not record the axioms they use, so an axiom
# anywhere in the ancestry outside HOL is a finding, here in a dependency.
run_check UsesTheory 1
require_grep "^BaseTheory.magic_ax: axiom$" "$log"
require_grep "^UsesTheory: 1 finding$" "$log"

# A single theorem still gets the ancestry's axioms reported.
run_check UsesTheory:uses_thm 1
require_grep "^BaseTheory.magic_ax: axiom$" "$log"

# A theory's own axioms are findings too.
run_check BaseTheory 1
require_grep "^BaseTheory.magic_ax: axiom$" "$log"

# Kernel-bypass calls in a theory's sources are findings; names in comments
# and strings are not.
run_check BypassTheory 1
require_grep "^consumer:src/BypassScript.sml:5: kernel bypass: disk_thm$" "$log"
require_grep "^BypassTheory: 1 finding$" "$log"
require_no_grep "RunCall\|unsafeCast\|PolyML" "$log"

# HOL's own sources are not scanned, even a library HOL builds on demand
# (aiLib calls OS.Process.system); a dependency package's sources are.
cat > "$project/src/HolLibScript.sml" <<'SML'
Theory HolLib
Libs aiLib
Theorem hol_lib_thm: T
Proof simp[]
QED
SML
cat > "$project/src/DepLibScript.sml" <<'SML'
Theory DepLib
Libs depShellLib
Theorem dep_lib_thm: T
Proof simp[]
QED
SML
run_check HolLibTheory 0
require_grep "^HolLibTheory: clean (1 theorem)$" "$log"
require_no_grep "kernel bypass" "$log"
run_check DepLibTheory 1
require_grep "^dep:src/depShellLib.sml:2: kernel bypass: OS.Process.system$" "$log"
require_grep "^DepLibTheory: 1 finding$" "$log"

# Reports are the same as separate checks, in selector order, even after a finding.
selectors=(CheatTheory CleanTheory UsesTheory HypothesesTheory BypassTheory CleanTheory)
expected=$tmpdir/batch-expected
: > "$expected"
for selector in "${selectors[@]}"; do
  grep -E '^(Cheat|Clean|Uses|Base|Hypotheses|Bypass)Theory[.:]|^consumer:src/' \
    "$tmpdir/check-$selector.log" >> "$expected"
done
run_check "${selectors[0]}" 1 "${selectors[@]:1}"
grep -E '^(Cheat|Clean|Uses|Base|Hypotheses|Bypass)Theory[.:]|^consumer:src/' "$log" > "$log.reports"
diff -u "$expected" "$log.reports"
# Plain checks inspect the restored data without launching HOL.
[[ $(grep -c $'^tool\tkind=run\t.*argv0=.*/bin/hol$' "$timing") -eq 0 ]]
[[ $(grep -c $'^phase\tname=build.plan\t' "$timing") -eq 1 ]]

# The retained HOL path must give exactly the same reports, including order,
# repeated selectors, dependency axioms and undischarged hypotheses.
plain_reports=$log.reports
run_check --with-fingerprints 1 "${selectors[@]}"
grep -E '^(Cheat|Clean|Uses|Base|Hypotheses|Bypass)Theory[.:]|^consumer:src/' "$log" > "$log.reports"
diff -u "$plain_reports" "$log.reports"
[[ $(grep -c $'^tool\tkind=run\t.*argv0=.*/bin/hol$' "$timing") -eq 1 ]]

# Selectors sharing an ancestry: a kernel bypass in the shared ancestor is
# reported under each selector that reaches it, as separate checks report it,
# and however many selectors there are, the sources are planned once.
cat > "$project/src/SharedBypassScript.sml" <<'SML'
Theory SharedBypass
val forge = Thm.disk_thm;
Theorem shared_thm: T
Proof simp[]
QED
SML
for user in UserA UserB; do
  cat > "$project/src/${user}Script.sml" <<SML
Theory $user
Ancestors SharedBypass
Theorem ${user}_thm: T
Proof simp[]
QED
SML
done
shared_selectors=(UserATheory UserBTheory:UserB_thm CleanTheory UserATheory SharedBypassTheory)
# Each check and the batch below plan with no record, so their planning
# compares.
for selector in "${shared_selectors[@]}"; do
  rm -rf "$project/.holbuild/plan"
  if [[ $selector == CleanTheory ]]; then run_check "$selector" 0; else run_check "$selector" 1; fi
done
require_grep '^consumer:src/SharedBypassScript.sml:2: kernel bypass: disk_thm$' "$tmpdir/check-UserATheory.log"
single_plans=$(grep -c $'^phase\tname=dependency.toposort\t' "$timing")
expected=$tmpdir/shared-expected
: > "$expected"
for selector in "${shared_selectors[@]}"; do
  grep -E '^(User[AB]|SharedBypass|Clean)Theory[.:]|^consumer:src/' \
    "$tmpdir/check-${selector//:/-}.log" >> "$expected"
done
rm -rf "$project/.holbuild/plan"
run_check "${shared_selectors[0]}" 1 "${shared_selectors[@]:1}"
grep -E '^(User[AB]|SharedBypass|Clean)Theory[.:]|^consumer:src/' "$log" > "$log.reports"
diff -u "$expected" "$log.reports"
[[ $(grep -c '^consumer:src/SharedBypassScript.sml:2: kernel bypass: disk_thm$' "$log.reports") -eq 4 ]]
[[ $(grep -c $'^phase\tname=dependency.toposort\t' "$timing") -eq "$single_plans" ]]
run_check --with-fingerprints 1 "${shared_selectors[@]}"
grep -E '^(User[AB]|SharedBypass|Clean)Theory[.:]|^consumer:src/' "$log" > "$log.reports"
diff -u "$expected" "$log.reports"

# Warm fingerprint checks still need a memory reservation; the data-only path
# needs none. The budget deliberately cannot admit a child.
for mode in --fingerprint --with-fingerprints; do
  admission_log=$tmpdir/admission-$mode.log
  if (cd "$project" && "$HOLBUILD_BIN" --cooperate-dir "$tmpdir/coop" \
      --machine-max-mem 1 --child-charge 2 check "$mode" CleanTheory) > "$admission_log" 2>&1; then
    echo "$mode ignored memory admission" >&2
    exit 1
  fi
  require_grep 'exceeds the machine budget' "$admission_log"
done
(cd "$project" && "$HOLBUILD_BIN" --cooperate-dir "$tmpdir/coop" \
  --machine-max-mem 1 --child-charge 2 check CleanTheory) > "$tmpdir/admission-plain.log" 2>&1
require_grep '^CleanTheory: clean (1 theorem)$' "$tmpdir/admission-plain.log"

cat > "$project/src/MetadataScript.sml" <<'SML'
Theory Metadata
val _ = save_thm ("rebound", ASSUME ``F``);
val _ = Theory.delete_binding "rebound";
val _ = save_thm ("rebound", TRUTH);
val _ = Theory.save_private_thm ("private_hyp", ASSUME ``T``);
val _ = save_thm ("oracle_thm", Thm.mk_oracle_thm "quote\"back\\slash" ([], ``T``));
val data = ThyDataSexp.new
  {thydataty = "check-quoted-symbols", merge = ThyDataSexp.append_merge,
   load = fn _ => (), other_tds = fn (s, _) => SOME s};
val _ = #export data (ThyDataSexp.List
  [ThyDataSexp.Sym "(", ThyDataSexp.Sym ")", ThyDataSexp.Sym "a|b",
   ThyDataSexp.Sym "line\nbreak"]);
SML
for side in Left Right; do
  cat > "$project/src/${side}Script.sml" <<SML
Theory $side
Ancestors Base
val _ = new_axiom ("${side}_ax", \`\`T\`\`);
SML
done
cat > "$project/src/DiamondScript.sml" <<'SML'
Theory Diamond
Ancestors Left Right Metadata
SML
run_check MetadataTheory 1 MetadataTheory:rebound DiamondTheory MetadataTheory
require_grep '^MetadataTheory.rebound: clean (1 theorem)$' "$log"
metadata_reports=$tmpdir/metadata.reports
grep -E '^(Metadata|Diamond|Left|Right|Base)Theory[.:]' "$log" > "$metadata_reports"
run_check --with-fingerprints 1 MetadataTheory MetadataTheory:rebound DiamondTheory MetadataTheory
grep -E '^(Metadata|Diamond|Left|Right|Base)Theory[.:]' "$log" > "$log.reports"
diff -u "$metadata_reports" "$log.reports"

run_check CleanTheory 1 CheatTheory
require_grep "^CleanTheory: clean (1 theorem)$" "$log"
require_grep "^CheatTheory: 1 finding$" "$log"
run_check CleanTheory 0 CheatTheory:fine_thm
require_grep "^CleanTheory: clean (1 theorem)$" "$log"
require_grep "^CheatTheory.fine_thm: clean (1 theorem)$" "$log"
run_check CheatTheory:cheated_thm 1 CheatTheory:fine_thm
require_grep "^CheatTheory.cheated_thm: 1 finding$" "$log"
require_grep "^CheatTheory.fine_thm: clean (1 theorem)$" "$log"

# Resolve every selector before building, and fail closed on a missing theorem.
run_check CleanTheory 1 MissingTheory
require_grep "holbuild: theory not found for check: MissingTheory" "$log"
require_no_grep 'name=build.plan' "$timing"
run_check CleanTheory 1 CheatTheory:
require_grep "holbuild: check requires THEORY or THEORY:THEOREM" "$log"
require_no_grep 'name=build.plan' "$timing"
run_check CleanTheory 1 CheatTheory:missing_thm
require_grep "holbuild: theorem not found: CheatTheory.missing_thm" "$log"

# A later ML load must not replace the accumulated failure flag.
cat > "$project/src/ResetAudit.sml" <<'SML'
val HolbuildCheckFailed = ref false;
structure ResetAudit = struct end;
SML
cat > "$project/src/ResetCheckScript.sml" <<'SML'
Theory ResetCheck
Libs ResetAudit
val _ = Theory.add_ML_dependency "ResetAudit";
Theorem clean_reset: T
Proof simp[]
QED
SML
run_check CheatTheory 1 ResetCheckTheory CleanTheory
require_grep "^CheatTheory: 1 finding$" "$log"
require_grep "^ResetCheckTheory: clean (1 theorem)$" "$log"
require_grep "^CleanTheory: clean (1 theorem)$" "$log"

# Audit helper names must not pull unrelated project modules into inference.
cat > "$project/src/Tag.sml" <<'SML'
val _ = load "MissingAuditModule";
SML
run_check CleanTheory 0 CheatTheory:fine_thm
require_no_grep 'could not infer\|MissingAuditModule' "$log"

for flag in --fingerprint --no-cache --bogus; do
  run_check CleanTheory 1 "$flag"
  require_grep "holbuild: unknown check option: $flag" "$log"
  require_no_grep 'name=check\.\|name=build.plan' "$timing"
done
run_check CheatTheory:missing_thm 1 CleanTheory
require_grep "holbuild: theorem not found: CheatTheory.missing_thm" "$log"
require_no_grep '^CleanTheory: clean' "$log"

# Expects check --fingerprint $1 to exit with status $2; leaves its output in
# $log and the fingerprint lines alone in $lines.
run_fingerprint() {
  local expected=$2 status
  local theories=("$1" "${@:3}")
  local label=${theories[*]}
  log=$tmpdir/fingerprint-${label//:/-}.log
  lines=$log.lines
  timing=$log.timing
  : > "$timing"
  set +e
  (cd "$project" && HOLBUILD_TIMING_LOG="$timing" "$HOLBUILD_BIN" check --fingerprint "${theories[@]}") > "$log" 2>&1
  status=$?
  set -e
  if [[ $status -ne $expected ]]; then
    echo "check --fingerprint ${theories[*]} exited $status, expected $expected" >&2
    cat "$log" >&2
    exit 1
  fi
  grep '^fingerprint	' "$log" > "$lines" || true
}

fingerprint_of() {
  awk -F '\t' -v thy="$1" -v kind="$2" -v name="$3" \
    '$2 == thy && $3 == kind && $4 == name { print $5 }' "$4"
}

run_fingerprint FpTheory 0
fp_lines=$tmpdir/fingerprint-before-rebuild.lines
cp "$lines" "$fp_lines"
if ! LC_ALL=C sort -c "$fp_lines"; then
  echo "fingerprint lines are not sorted" >&2
  exit 1
fi
line_format='^fingerprint\t[A-Za-z0-9_]+Theory\t(axiom|definition|theorem)\t[^\t]+\t[0-9a-f]{64}\t[^\t]+$'
if grep -qvP "$line_format" "$fp_lines"; then
  echo "malformed fingerprint line" >&2
  grep -vP "$line_format" "$fp_lines" >&2
  exit 1
fi
require_grep "^fingerprint	FpTheory	definition	flip_def	[0-9a-f]*	-$" "$fp_lines"
require_grep "^fingerprint	FpTheory	theorem	lam_x	[0-9a-f]*	-$" "$fp_lines"
# Definitions and axioms are not listed again as theorems.
require_no_grep "^fingerprint	FpTheory	theorem	flip_def	" "$fp_lines"
# HOL's own theories are part of the ancestry.
require_grep "^fingerprint	boolTheory	axiom	ETA_AX	" "$fp_lines"
lam_x=$(fingerprint_of FpTheory theorem lam_x "$fp_lines")
lam_y=$(fingerprint_of FpTheory theorem lam_y "$fp_lines")
lam_neg=$(fingerprint_of FpTheory theorem lam_neg "$fp_lines")
if [[ -z "$lam_x" || "$lam_x" != "$lam_y" || "$lam_x" == "$lam_neg" ]]; then
  echo "alpha-equivalent statements must agree and different ones differ: $lam_x $lam_y $lam_neg" >&2
  exit 1
fi
# The script's in-session fingerprint of the statement is the same.
if [[ "$(cat "$tmpdir/term-fingerprint.txt")" != "$lam_x" ]]; then
  echo "HolbuildFingerprint.term disagrees with check --fingerprint" >&2
  exit 1
fi

# A rebuild gives the same lines.
echo "(* rebuilt *)" >> "$project/src/FpScript.sml"
run_fingerprint FpTheory 0
require_grep "FpTheory built" "$log"
if ! cmp -s "$fp_lines" "$lines"; then
  echo "fingerprints changed across a rebuild" >&2
  diff "$fp_lines" "$lines" >&2 || true
  exit 1
fi

run_fingerprint CheatTheory 0
require_grep "^fingerprint	CheatTheory	theorem	cheated_thm	[0-9a-f]*	cheat$" "$lines"
require_grep "^fingerprint	CheatTheory	theorem	fine_thm	[0-9a-f]*	-$" "$lines"

# v1 sorts by encoded bytes, including each free variable name's length.
run_fingerprint HypothesesTheory 0
require_grep '^fingerprint	HypothesesTheory	theorem	assumed_thm	7dd6e833cb22060009b85aa7488f6f08ccac832e33833caef3cd833ed7320e9e	-$' "$lines"

run_fingerprint UsesTheory 0
require_grep "^fingerprint	BaseTheory	axiom	magic_ax	[0-9a-f]*	-$" "$lines"

# Shared ancestors and repeated targets appear once in the sorted union.
LC_ALL=C sort -u "$fp_lines" "$tmpdir/fingerprint-CheatTheory.log.lines" \
  "$tmpdir/fingerprint-UsesTheory.log.lines" > "$tmpdir/fingerprint-union.lines"
run_fingerprint UsesTheory 0 CheatTheory FpTheory UsesTheory
cmp "$tmpdir/fingerprint-union.lines" "$lines"
[[ $(grep -c $'^tool\tkind=run\t.*argv0=.*/bin/hol$' "$timing") -eq 1 ]]
require_no_grep 'could not infer\|MissingAuditModule' "$log"
run_fingerprint FpTheory 1 CheatTheory:fine_thm
require_grep "holbuild: check --fingerprint takes a theory, not THEORY:THEOREM" "$log"

# --with-fingerprints checks the selectors and prints their theories' listing
# in the same HOL session; the exit status is the check's.
run_check --with-fingerprints 0 FpTheory CheatTheory:fine_thm
[[ $(grep -c $'^tool\tkind=run\t.*argv0=.*/bin/hol$' "$timing") -eq 1 ]]
require_grep "^CheatTheory.fine_thm: clean (1 theorem)$" "$log"
grep '^fingerprint	' "$log" > "$log.lines" || true
require_grep "^FpTheory: clean" "$log"
LC_ALL=C sort -u "$fp_lines" "$tmpdir/fingerprint-CheatTheory.log.lines" > "$tmpdir/with-fingerprints.expected"
cmp "$tmpdir/with-fingerprints.expected" "$log.lines"
run_check --with-fingerprints 1 CheatTheory:cheated_thm
require_grep "^CheatTheory.cheated_thm: 1 finding$" "$log"
require_grep "^fingerprint	CheatTheory	theorem	cheated_thm	[0-9a-f]*	cheat$" "$log"
run_check --with-fingerprints 1
require_grep "holbuild: check --with-fingerprints requires at least one selector" "$log"

run_fingerprint CheatTheory:fine_thm 1
require_grep "holbuild: check --fingerprint takes a theory, not THEORY:THEOREM" "$log"

run_check CheatTheory:missing_thm 1
require_grep "holbuild: theorem not found: CheatTheory.missing_thm" "$log"

run_check MissingTheory 1
require_grep "holbuild: theory not found for check: MissingTheory" "$log"

run_check CheatTheory: 1
require_grep "holbuild: check requires THEORY or THEORY:THEOREM" "$log"

help_log=$tmpdir/help.log
"$HOLBUILD_BIN" check --help > "$help_log"
require_grep "holbuild \[GLOBAL OPTIONS\] check \[--json\] THEORY\[:THEOREM\]" "$help_log"

if find "$project/.holbuild" -maxdepth 1 -name 'holbuild-check-*.sml' -print -quit | grep -q .; then
  echo "check left its generated script behind" >&2
  exit 1
fi

# A [run].heap holding an older CheatTheory must not hide the rebuilt one.
cat >> "$project/holproject.toml" <<'TOML'

[[heap]]
name = "main"
output = ".holbuild/heap/main.save"
objects = ["CheatTheory"]

[run]
heap = ".holbuild/heap/main.save"
TOML
(cd "$project" && "$HOLBUILD_BIN" -j2 heap main) > "$tmpdir/heap.log" 2>&1
python3 - "$project/src/CheatScript.sml" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
path.write_text(path.read_text().replace("  F\nProof\n  cheat\n", "  T\nProof\n  simp[]\n"))
PY
run_check CheatTheory 0
require_grep "^CheatTheory: clean (2 theorems)$" "$log"

# A compact stored term can expand to far more text than the HOL heap can
# hold, because every occurrence of a shared type contributes its full encoding.
project=$tmpdir/wide-fingerprint
write_simple_project "$project" wide-fingerprint
cat > "$project/src/WideType.sml" <<'SML'
structure WideType = struct
fun make 0 = Type.bool
  | make n =
      let val child = make (n - 1)
      in Type.mk_thy_type {Thy = "min", Tyop = "fun", Args = [child, child]} end
end
SML
cat > "$project/src/WideFingerprintScript.sml" <<'SML'
Theory WideFingerprint
Ancestors bool
open HolKernel boolSyntax
fun repeated t 0 = t
  | repeated t n =
      let val child = repeated t (n - 1)
      in mk_conj (child, child) end
val t = mk_arb (WideType.make 10)
val _ = save_thm ("wide_thm", REFL (repeated (mk_eq (t, t)) 9))
SML
wide_log=$tmpdir/wide-fingerprint.log
(cd "$project" && "$HOLBUILD_BIN" build WideFingerprintTheory) > "$wide_log" 2>&1
wide_digest=cf2320b658b1d82610745f00f9249dbba3cf7b0e371d523c41661a7441815038
wide_row=$'^fingerprint\tWideFingerprintTheory\ttheorem\twide_thm\t'"${wide_digest}"$'\t-$'
expected_backend=$(python3 - <<'PY'
import ctypes
import os
import sys

if sys.platform == "darwin":
    paths = [
        "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib",
        "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib",
    ]
    paths = [path for path in paths if os.path.isfile(path)]
else:
    paths = ["libcrypto.so.3"]

for path in paths:
    try:
        ctypes.CDLL(path)
    except OSError:
        continue
    print("openssl")
    break
else:
    print("portable")
PY
)

run_wide_check() {
  local backend=$1 count openssl=0 portable=0
  (cd "$project" && HOLBUILD_TEST_FINGERPRINT_BACKENDS=1 \
    "$HOLBUILD_BIN" --max-heap 256 check --with-fingerprints WideFingerprintTheory) \
    > "$wide_log" 2> "$wide_log.err" || {
    cat "$wide_log.err" >&2
    return 1
  }
  require_grep '^WideFingerprintTheory: clean (1 theorem)$' "$wide_log"
  require_grep "$wide_row" "$wide_log"
  count=$(grep -c '^fingerprint[[:space:]]' "$wide_log")
  case $backend in
    openssl) openssl=$count ;;
    portable) portable=$count ;;
  esac
  require_grep "^holbuild: fingerprint backends: openssl=$openssl portable=$portable$" "$wide_log.err"
}
(
  unset HOLBUILD_TEST_LIBCRYPTO
  run_wide_check "$expected_backend"
)
HOLBUILD_TEST_LIBCRYPTO=/nonexistent/libcrypto.so.3 run_wide_check portable

cat > "$tmpdir/wide-sessions.sml" <<'SML'
(* The hypotheses agree through a type that expands to 452,984,819 bytes. *)
val ty = WideType.make 24;
fun hypothesis name =
  let val v = Term.mk_var (name, ty)
  in Term.mk_comb (Term.mk_abs (v, boolSyntax.T), v) end;
val th = Drule.ADD_ASSUM (hypothesis "z") (Drule.ADD_ASSUM (hypothesis "aa") boolLib.TRUTH);
val _ = print ("wide hypotheses digest: " ^ HolbuildFingerprint.thm th ^ "\n");
SML
(cd "$project" && "$HOLBUILD_BIN" --max-heap 256 run --from WideFingerprintTheory "$tmpdir/wide-sessions.sml") \
  > "$wide_log" 2>&1
require_grep '^wide hypotheses digest: 57eeb7f7b27f84ca73f87d49e3ec438f23523e5e58240eb3840af2686203509a$' "$wide_log"

cat > "$tmpdir/subtype-budget.sml" <<'SML'
(* Each subtype fits in 64 KiB. Keeping a flat copy of every level exceeds the heap. *)
fun chain 0 ty = ty
  | chain n ty = chain (n - 1) (Type.mk_thy_type {Thy = "list", Tyop = "list", Args = [ty]});
val term = Term.mk_var ("x", chain 4100 Type.bool);
val _ = print ("subtype chain digest: " ^ HolbuildFingerprint.term term ^ "\n");
SML
(cd "$project" && "$HOLBUILD_BIN" --max-heap 96 run --from WideFingerprintTheory "$tmpdir/subtype-budget.sml") \
  > "$wide_log" 2>&1
require_grep '^subtype chain digest: f1ffa4ccb9f70e0f9c59ff1d8fc914ad8a888bd120007bd23b97c37bf5073953$' "$wide_log"

# check builds plain, as heap does: no step timeout, no checkpoints, and it
# reuses theories built by build --skip-proof-steps --skip-checkpoints.
slow=$tmpdir/slow
write_simple_project "$slow" slow
printf 'tactic_timeout = 0.1\n' >> "$slow/holproject.toml"
cat > "$slow/src/SlowScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Slow";
fun slow_tac g = (OS.Process.sleep (Time.fromReal 0.45); ACCEPT_TAC TRUTH g);
Theorem slow_thm:
  T
Proof
  slow_tac
QED
val _ = export_theory();
SML

project=$slow
run_check SlowTheory 0
require_grep "^SlowTheory: clean (1 theorem)$" "$log"
if find "$slow/.holbuild" -name '*.save' -print -quit | grep -q .; then
  echo "check left checkpoints behind" >&2
  exit 1
fi

printf '(* edited *)\n' >> "$slow/src/SlowScript.sml"
(cd "$slow" && "$HOLBUILD_BIN" build --skip-proof-steps --skip-checkpoints SlowTheory) > "$tmpdir/slow-plain-build.log" 2>&1
rm -rf "$slow/.holbuild"
run_check SlowTheory 0
require_grep "SlowTheory restored from cache" "$log"
require_grep "^SlowTheory: clean (1 theorem)$" "$log"

# [run].loads build plain too: the load is the checked theory, edited and
# built by build --skip-proof-steps --skip-checkpoints.
cat >> "$slow/holproject.toml" <<'TOML'

[run]
loads = ["SlowTheory"]
TOML
printf '(* edited again *)\n' >> "$slow/src/SlowScript.sml"
(cd "$slow" && "$HOLBUILD_BIN" build --skip-proof-steps --skip-checkpoints SlowTheory) > "$tmpdir/slow-plain-build2.log" 2>&1
run_check SlowTheory 0
require_grep "^SlowTheory: clean (1 theorem)$" "$log"
if find "$slow/.holbuild" -name '*.save' -print -quit | grep -q .; then
  echo "check left checkpoints behind building [run].loads" >&2
  exit 1
fi

# check's prebuild moves a preload at or above the threshold out of the
# counted heap with a transient save it removes at once; below it, it
# doesn't. A plain build never does.
project=$tmpdir/promote
write_simple_project "$project" promote
for name in PromoteSmall PromoteLarge PromoteBuild; do
  cat > "$project/src/${name}Script.sml" <<SML
Theory $name
Theorem ${name}_thm: T
Proof simp[]
QED
SML
done
# The child itself removes the transient heap as soon as it is saved: it
# is gone from the stage, the child's working directory, by the time the
# script runs.
cat > "$project/src/PromoteLargeScript.sml" <<'SML'
Theory PromoteLarge
val _ = if OS.FileSys.access ("holbuild-preload.sml", []) andalso
           not (OS.FileSys.access ("holbuild-preload.sml.promote.save", []))
        then () else raise Fail "the promoted preload's heap is still in the stage";
Theorem PromoteLarge_thm: T
Proof simp[]
QED
SML
child_log() { printf '%s\n' "$project/.holbuild/logs/current/promote/$1/build.log"; }
run_check PromoteSmallTheory 0
require_grep '^PromoteSmallTheory: clean (1 theorem)$' "$log"
require_grep '^holbuild preload in_use=[0-9]* threshold=1073741824 not promoted$' "$(child_log PromoteSmallTheory)"
HOLBUILD_PROMOTE_PRELOAD_BYTES=1 run_check PromoteLargeTheory 0
require_grep '^PromoteLargeTheory: clean (1 theorem)$' "$log"
require_grep '^holbuild preload in_use=[1-9][0-9]* threshold=1 promoted share=[a-z]* share_s=[0-9.]* save_s=[0-9.]* size=[1-9][0-9]*$' \
  "$(child_log PromoteLargeTheory)"
if find "$project/.holbuild" -name '*.save' -print -quit | grep -q .; then
  echo "check left a promoted preload's heap behind" >&2
  exit 1
fi
(cd "$project" && HOLBUILD_PROMOTE_PRELOAD_BYTES=0 "$HOLBUILD_BIN" build --skip-checkpoints PromoteBuildTheory) \
  > "$tmpdir/promote-build.log" 2>&1
require_file "$(child_log PromoteBuildTheory)"
require_no_grep 'holbuild preload' "$(child_log PromoteBuildTheory)"
# A theory check builds pipelined (outline first, or ahead of a parent)
# promotes too.
cat > "$project/src/PromoteParentScript.sml" <<'SML'
Theory PromoteParent
Theorem PromoteParent_thm: T
Proof simp[]
QED
SML
cat > "$project/src/PromoteChildScript.sml" <<'SML'
Theory PromoteChild
Ancestors PromoteParent
Theorem PromoteChild_thm: T
Proof simp[]
QED
SML
(cd "$project" && HOLBUILD_CACHE_TRACE=1 HOLBUILD_PROMOTE_PRELOAD_BYTES=0 "$HOLBUILD_BIN" -j4 check PromoteChildTheory) \
  > "$tmpdir/promote-pipelined.log" 2>&1
require_grep '^PromoteChildTheory: clean (1 theorem)$' "$tmpdir/promote-pipelined.log"
require_grep 'pipeline: committed: PromoteParentTheory' "$tmpdir/promote-pipelined.log"
for name in PromoteParent PromoteChild; do
  require_grep '^holbuild preload in_use=[0-9]* threshold=0 promoted ' "$(child_log ${name}Theory)"
done
if find "$project/.holbuild" -name '*.save' -print -quit | grep -q .; then
  echo "a pipelined check left a promoted preload's heap behind" >&2
  exit 1
fi

# A cold batch builds both targets; a later batch reuses the deepest checkpoint.
project=$tmpdir/batch-checkpoint
write_simple_project "$project" batch-checkpoint
cat > "$project/src/BatchParentScript.sml" <<'SML'
Theory BatchParent
Theorem parent_thm: T
Proof simp[]
QED
SML
cat > "$project/src/BatchChildScript.sml" <<'SML'
Theory BatchChild
Ancestors BatchParent
Theorem child_thm: T
Proof ACCEPT_TAC parent_thm
QED
SML
run_check BatchParentTheory 0 BatchChildTheory
require_grep '^BatchParentTheory built$' "$log"
require_grep '^BatchChildTheory built$' "$log"
require_grep '^BatchParentTheory: clean (1 theorem)$' "$log"
require_grep '^BatchChildTheory: clean (1 theorem)$' "$log"
cat > "$project/src/StateProbe.sml" <<SML
val _ =
  let val out = TextIO.openOut "$tmpdir/check-hierarchy"
  in
    TextIO.output (out, String.concatWith "\\n" (PolyML.SaveState.showHierarchy ()));
    TextIO.closeOut out
  end;
structure StateProbe = struct end;
SML
cat >> "$project/src/BatchChildScript.sml" <<'SML'
val _ = Theory.add_ML_dependency "StateProbe";
SML
(cd "$project" && "$HOLBUILD_BIN" build StateProbe BatchChildTheory) > "$tmpdir/batch-checkpoint-build.log" 2>&1
run_check --with-fingerprints 0 BatchParentTheory BatchChildTheory
require_grep 'BatchChildScript.sml.deps/.*/deps_loaded.save' "$tmpdir/check-hierarchy"
require_grep '^BatchParentTheory: clean (1 theorem)$' "$log"
require_grep '^BatchChildTheory: clean (1 theorem)$' "$log"
