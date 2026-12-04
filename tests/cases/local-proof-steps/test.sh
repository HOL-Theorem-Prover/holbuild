#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]] &&
   ! grep -q susp_uptodate "$HOLDIR/src/marker/markerLib.sml"; then
  echo "expected the theory-modules HOL's markerLib to define susp_uptodate" >&2
  exit 1
fi

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
use_case_cache "$tmpdir/cache"
project="$tmpdir/project"
mkdir -p "$project/src"
{ write_schema2_prelude; cat <<'TOML'
[project]
name = "local-proof-steps"
[build]
members = ["src"]
TOML
} > "$project/holproject.toml"

cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors arithmetic
Libs markerLib

fun event text = TextIO.output (TextIO.stdErr, text ^ "\n");

Theorem partial:
  T /\ T
Proof
  CONJ_TAC >- suspend "left" >- suspend "right"
QED
Resume partial[left]:
  (event "LOCAL_LEFT"; ACCEPT_TAC TRUTH)
QED

local
Triviality hidden:
  T
Proof
  ACCEPT_TAC TRUTH
QED
  val local_tac = (fn g =>
    (OS.Process.sleep (Time.fromMilliseconds 20); ACCEPT_TAC hidden g));
  fun split_scoped g = (event "LOCAL_SCOPED"; CONJ_TAC g);
  val holbuild_begin_theorem = ();
  val local_measure = qexists_tac `measure I`;
  local
    val nested_tac = local_tac;
  in
Triviality nested:
  T
Proof
  nested_tac
QED
  end
in
Theorem scoped:
  T /\ (1 = 1)
Proof
  split_scoped >- local_tac >- REFL_TAC
QED
Resume partial[right]:
  (event "LOCAL_RIGHT"; local_tac)
QED
Definition local_rec_def:
  local_rec n = if n = 0 then 0 else local_rec (n - 1)
Termination
  local_measure >> simp []
End
end
Finalise partial
val _ = event "LOCAL_AFTER";
val _ = export_theory ();
SML
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Theorem downstream:
  T /\ T
Proof
  ACCEPT_TAC partial
QED
SML

require_no_local_checkpoints() {
  if find "$1/.holbuild/checkpoints" -type f \
      | grep -E '/(hidden|nested|scoped|partial_right|local_rec_def)_.*\.save'; then
    echo "saved a checkpoint inside local" >&2
    exit 1
  fi
}

for mode in native steps pipeline-native pipeline-steps; do
  cp -r "$project" "$tmpdir/$mode"
  flags=(--no-cache)
  target=ATheory
  [[ "$mode" != native && "$mode" != pipeline-native ]] || flags+=(--skip-proof-steps)
  [[ "$mode" != steps ]] || flags+=(--trace-steps --checkpoint-seconds 0)
  [[ "$mode" != pipeline-* ]] || target=BTheory
  log="$tmpdir/$mode.log"
  if ! (cd "$tmpdir/$mode" && HOLBUILD_CACHE_TRACE=1 HOLBUILD_ECHO_CHILD_LOGS=1 \
        "$HOLBUILD_BIN" -j4 build "${flags[@]}" "$target") > "$log" 2>&1; then
    cat "$log" >&2
    exit 1
  fi
  if [[ "$mode" == pipeline-* ]]; then
    require_grep 'dispatch pipelined: .*ATheory' "$log"
    require_grep 'gate passed: ATheory' "$log"
    expected=$(printf '%s\n' LOCAL_LEFT LOCAL_SCOPED LOCAL_RIGHT LOCAL_AFTER)
    if [[ $(grep -E '^LOCAL_(LEFT|SCOPED|RIGHT|AFTER)$' "$log") != "$expected" ]]; then
      echo "the lexical theorem or suspend/Resume group did not run inline ($mode)" >&2
      cat "$log" >&2
      exit 1
    fi
  fi
done

for ext in sml sig dat; do
  cmp "$tmpdir/native/.holbuild/obj/src/ATheory.$ext" "$tmpdir/steps/.holbuild/obj/src/ATheory.$ext"
done
for proof in hidden nested scoped 'partial\[right\]' local_rec_def; do
  require_grep "holbuild proof-ir before theorem=$proof " "$tmpdir/steps.log"
done
require_grep 'holbuild termination condition goal for local_rec_def' "$tmpdir/steps.log"
checkpoint_root="$tmpdir/steps/.holbuild/checkpoints"
require_file "$(find "$checkpoint_root" -name 'partial_left_*_context.save' -print -quit)"
context_dirs=$(find "$checkpoint_root" -type f \
  \( -name 'partial_context.save' -o -name 'partial_left_*_context.save' \) -printf '%h\n' | sort -u)
checkpoint_dirs=$(find "$checkpoint_root" -type d \
  \( -path '*.theorems/*/*/*' ! -name '.failed' -o -name '*.decls' \) | sort)
if [[ "$checkpoint_dirs" != "$context_dirs" ]]; then
  echo "unexpected checkpoint directories" >&2
  diff -u <(printf '%s\n' "$context_dirs") <(printf '%s\n' "$checkpoint_dirs") >&2 || true
  exit 1
fi
require_no_local_checkpoints "$tmpdir/steps"

log="$tmpdir/local-theorem-plan.log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan ATheory:theorem:scoped) > "$log" 2>&1
require_grep 'holbuild proof-ir plan ATheory:scoped ' "$log"
log="$tmpdir/local-termination-plan.log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan ATheory:termination:local_rec_def) > "$log" 2>&1
require_grep 'holbuild proof-ir plan termination ATheory:local_rec_def ' "$log"

script="$tmpdir/steps/src/AScript.sml"
sed 's/split_scoped >- local_tac >- REFL_TAC/split_scoped >- local_tac >- ((fn g => (OS.Process.sleep (Time.fromSeconds 4); ALL_TAC g)) >> REFL_TAC)/' \
  "$project/src/AScript.sml" > "$script"
timeout_log="$tmpdir/timeout.log"
if (cd "$tmpdir/steps" && "$HOLBUILD_BIN" build --no-cache ATheory) > "$timeout_log" 2>&1; then
  echo "local proof escaped the default step timeout" >&2
  exit 1
fi
require_grep 'tactic timed out.*2\.5' "$timeout_log"
require_grep 'fragment:.*OS.Process.sleep' "$timeout_log"
awk '/^failed tactic top input goal:$/ { goal = 1; next }
     /^(child failure|instrumented log):/ { goal = 0 }
     goal' "$timeout_log" > "$tmpdir/timeout-goal.log"
require_grep '^[[:space:]]*1 = 1[[:space:]]*$' "$tmpdir/timeout-goal.log"
require_grep 'from: theorem-context checkpoint after partial_left_' "$timeout_log"
require_no_local_checkpoints "$tmpdir/steps"

for kind in resume termination; do
  case "$kind" in
    resume)
      decl='^Resume partial\[right\]:'
      name='partial\[right\]'
      tac='(event "LOCAL_RIGHT"; local_tac)'
      ;;
    termination)
      decl='^Definition local_rec_def:'
      name=local_rec_def
      tac='local_measure >> simp \[\]'
      ;;
  esac
  sed "s/$tac/ALL_TAC >> FAIL_TAC \"$kind failed\"/" \
    "$project/src/AScript.sml" > "$script"
  line=$(grep -n "$decl" "$script" | cut -d: -f1)
  log="$tmpdir/$kind-failure.log"
  if (cd "$tmpdir/steps" && "$HOLBUILD_BIN" build --no-cache ATheory) > "$log" 2>&1; then
    echo "expected the local $kind to fail" >&2
    exit 1
  fi
  require_grep "$kind: $name (line $line)" "$log"
  require_grep "fragment: FAIL_TAC \"$kind failed\"" "$log"
  require_no_local_checkpoints "$tmpdir/steps"
done

cat > "$project/src/SkippedScript.sml" <<'SML'
Theory Skipped
Libs markerLib

Theorem finished:
  T
Proof
  ACCEPT_TAC TRUTH
QED

Resume finished[outer]:
  FAIL_TAC "no outer goal"
QED
val _ = prove (``T``, ACCEPT_TAC TRUTH);

local
in
Resume finished[inner]:
  FAIL_TAC "no local goal"
QED
val _ = prove (``T``, ACCEPT_TAC TRUTH);
end
SML
log="$tmpdir/skipped-resume.log"
if ! (cd "$project" && HOLBUILD_ECHO_CHILD_LOGS=1 \
      "$HOLBUILD_BIN" build --no-cache --trace-steps SkippedTheory) > "$log" 2>&1; then
  cat "$log" >&2
  exit 1
fi
require_grep 'holbuild proof-ir plan theorem=finished ' "$log"
require_no_grep 'holbuild proof-ir plan theorem=finished\[' "$log"

repeat_script="$project/src/RepeatedScript.sml"
cat > "$repeat_script" <<'SML'
Theory Repeated

local
in
Triviality aux:
  T
Proof
  ACCEPT_TAC TRUTH
QED
end

local
  val slow_tac = (fn g =>
    (OS.Process.sleep (Time.fromMilliseconds 20); ACCEPT_TAC TRUTH g));
in
Triviality aux:
  T
Proof
  slow_tac
QED
end
SML
log="$tmpdir/local-timing.log"
(cd "$project" && HOLBUILD_ECHO_CHILD_LOGS=1 "$HOLBUILD_BIN" build --no-cache RepeatedTheory) > "$log" 2>&1
require_grep 'holbuild hol-phases .*holtactics=[1-9]' "$log"

sed -i 's/^  slow_tac$/  FAIL_TAC "second aux failed"/' "$repeat_script"
second_aux=$(grep -n '^Triviality aux:' "$repeat_script" | tail -n 1 | cut -d: -f1)
log="$tmpdir/repeated-failure.log"
if (cd "$project" && "$HOLBUILD_BIN" build --no-cache RepeatedTheory) > "$log" 2>&1; then
  echo "expected the second local aux to fail" >&2
  exit 1
fi
require_grep "theorem: aux (line $second_aux)" "$log"
require_grep 'fragment: FAIL_TAC "second aux failed"' "$log"

cat >> "$repeat_script" <<'SML'

Definition aux:
  repeat_aux n = if n = 0 then 0 else repeat_aux (n - 1)
Termination
  WF_REL_TAC `measure I` >> simp []
End
SML
log="$tmpdir/termination-plan.log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan RepeatedTheory:aux) > "$log" 2>&1
require_grep 'holbuild proof-ir plan termination RepeatedTheory:aux ' "$log"

cat >> "$repeat_script" <<'SML'

Theorem aux:
  T
Proof
  exact_tac TRUTH
QED
SML
log="$tmpdir/repeated-plan.log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan RepeatedTheory:aux) > "$log" 2>&1
require_grep 'exact_tac TRUTH' "$log"

sed -i 's/^Definition local_rec_def:/Definition scoped:/' "$project/src/AScript.sml"
log="$tmpdir/same-name-local-plan.log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan ATheory:termination:scoped) > "$log" 2>&1
require_grep 'holbuild proof-ir plan termination ATheory:scoped ' "$log"
(cd "$project" && "$HOLBUILD_BIN" execution-plan ATheory:scoped) > "$log" 2>&1
require_grep 'holbuild proof-ir plan ATheory:scoped ' "$log"
