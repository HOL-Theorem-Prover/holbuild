#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# A build marked --probes-may-follow prints a handle for each failing step and
# each hole, and keeps a state for the points that have one.  An unmarked
# build prints no handle and keeps no state.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
use_case_cache "$tmpdir/cache"
store=$tmpdir/cache/checkpoint-store

project=$tmpdir/project
write_simple_project "$project" probe-points

cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

type cheat = int;

val label_record = {cheat = 1};
val accepts = fn (t : tactic) => true;

Theorem step_hole:
  T /\ T
Proof
  conj_tac
  >- simp[]
  >- cheat
QED

Theorem unsplit_hole:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat)
  >- simp[]
QED

Theorem alternates:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => ((cheat THEN_LT NTH_GOAL ALL_TAC 1) ORELSE cheat))
  >- simp[]
QED

Theorem revisited:
  T /\ T
Proof
  conj_tac >> SUBGOAL_THEN ``T`` (fn th => cheat) >> simp[]
QED

Theorem listed_holes:
  T /\ T
Proof
  conj_tac >>> ALLGOALS cheat
QED

local
  val closer = simp[]
in
Theorem in_local:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat) >- closer
QED
end

Theorem tail_hole:
  T /\ T
Proof
  conj_tac >- cheat >- simp[]
QED

Theorem all_goals_hole:
  T /\ T
Proof
  conj_tac >> cheat
QED

Theorem binds_cheat:
  T
Proof
  let val cheat = simp[] in cheat end
QED

Theorem binds_list:
  T
Proof
  (case [simp[]] of [cheat] => cheat | _ => ALL_TAC)
QED

Theorem opens_cheat:
  T
Proof
  let open Tactical in simp[] >> (cheat ORELSE ALL_TAC) end
QED

Theorem commented_binder:
  T
Proof
  (fn (* the tactic *) cheat => cheat) (simp[])
QED

Theorem string_open:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => (print "open"; cheat))
  >- simp[]
QED

Theorem qualified_binder:
  T
Proof
  (fn (x, cheat : Tactical.tactic) => cheat) ((), simp[])
QED

Theorem recovered:
  T
Proof
  TRY (FAIL_TAC "recovered") >> simp[]
QED

Theorem cond_hole:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => (if accepts cheat = true then cheat else ALL_TAC))
  >- simp[]
QED

Theorem pattern_ops:
  T
Proof
  (fn (cheat : Tactical.tactic, n : int) => cheat) (simp[], ~1)
QED

Theorem string_gap:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => (print "a\   \"; cheat))
  >- simp[]
QED

Theorem recovered_select:
  T /\ T
Proof
  TRY (conj_tac >- ALL_TAC) >> conj_tac >> simp[]
QED

Theorem record_binder:
  T
Proof
  (fn {tac = cheat} => cheat) {tac = simp[]}
QED

Theorem record_type:
  T
Proof
  (fn (r : {cheat : int}) => simp[]) {cheat = 1}
QED

Theorem record_shorthand:
  T
Proof
  (fn {cheat : tactic} => cheat) {cheat = simp[]}
QED

Theorem type_named_cheat:
  T
Proof
  (fn (x : cheat) => simp[]) 1
QED

Theorem type_decl:
  T
Proof
  let type row = {cheat : int} in simp[] end
QED

Theorem exception_decl:
  T
Proof
  let exception cheat in simp[] end
QED

Theorem and_after_type:
  T
Proof
  let val x = true : bool and cheat = ALL_TAC in cheat >> simp[] end
QED

Theorem op_exception_decl:
  T
Proof
  let exception op cheat in simp[] end
QED

Theorem datatype_decl:
  T
Proof
  let datatype shape = cheat | other in simp[] end
QED

Theorem datatype_record_arg:
  T
Proof
  let datatype shape = Plain | Boxed of {cheat : int} in cheat end
QED

Theorem type_variable_named_cheat:
  T
Proof
  let type 'cheat box = 'cheat list in cheat end
QED

Theorem type_and_hole:
  T
Proof
  (fn (x : cheat) => cheat) 1
QED

Theorem type_rhs_hole:
  T
Proof
  let type alias = cheat in cheat end
QED

Theorem op_cheat:
  T
Proof
  (op cheat) >> simp[]
QED

Theorem parameterized_type_decl:
  T
Proof
  let type ('a, 'b) cheat = 'a * 'b in simp[] end
QED

Theorem numeric_label:
  T
Proof
  (fn {1 = cheat, ...} => cheat) (simp[], 2)
QED

Theorem selector_label:
  T
Proof
  (fn g => (ignore (# cheat label_record); simp[] g))
QED

Theorem attributed[simp]:
  T
Proof
  cheat
QED

Theorem commented_hole:
  T
Proof
  (cheat (* todo *))
QED

type 'a cheat = 'a list;

Theorem postfix_type_hole:
  T
Proof
  (fn (x : bool cheat) => cheat) []
QED

Theorem paren_type_hole:
  T
Proof
  (fn (x : (bool) cheat) => cheat) []
QED

Theorem paren_type_datatype:
  T
Proof
  let datatype d = C of (bool) cheat in cheat end
QED

Theorem record_type_val:
  T
Proof
  let val (x : {a : int} cheat) = [] in cheat end
QED

Theorem infix_after_type:
  T
Proof
  (ALL_TAC : tactic) THEN cheat
QED

Theorem datatype_first_constructor:
  T
Proof
  let val u = accepts cheat datatype d = cheat in simp[] end
QED

datatype cheat = Cheat_D;

Theorem datatype_replication:
  T
Proof
  let datatype d = datatype cheat in cheat end
QED

Theorem nonfix_cheat:
  T
Proof
  let nonfix cheat in cheat end
QED

type 'a cheat = 'a list;

Theorem type_variable_argument:
  T
Proof
  let type 'a alias = 'a cheat in cheat end
QED

Theorem built_hole:
  T
Proof
  ALL_TAC >> ACCEPT_TAC (prove (``T``, cheat))
QED

Theorem product_then_name:
  T
Proof
  let fun g (t : tactic) = 3 val n = 2 * g ALL_TAC in cheat end
QED

Theorem char_then_hole:
  T
Proof
  let fun g (c : char) (t : tactic) = t in g #"x" cheat end
QED

infix 1 cheat;

Theorem op_infix:
  T
Proof
  TRY (op cheat)
QED

val _ = export_theory();
SML

cat > "$project/src/LScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "L";

Theorem open_select:
  T /\ T
Proof
  conj_tac >- ALL_TAC >- simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/NScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "N";

Theorem no_match:
  T /\ T
Proof
  conj_tac >~ [`F`] >> simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/FinScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fin";

Theorem unfinished:
  T
Proof
  ALL_TAC
QED

val _ = export_theory();
SML

cat > "$project/src/OScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "O";

Theorem bad_arg:
  T
Proof
  metis_tac [SPEC ``1`` TRUTH]
QED

val _ = export_theory();
SML

cat > "$project/src/RScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "R";

Theorem nested_arg:
  T /\ T
Proof
  conj_tac >- simp[] >- metis_tac [SPEC ``1`` TRUTH]
QED

val _ = export_theory();
SML

cat > "$project/src/QScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Q";

Theorem moved:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("d=$(mktemp -d) && cp -a " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^
   "/. $d && rm -rf " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^
   " && ln -s $d " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)));

val _ = export_theory();
SML

cat > "$project/src/SScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "S";

Theorem forged_parent:
  T
Proof
  cheat
QED

val _ =
  let
    val points = #points_dir (valOf (!HolbuildProbePoints.config_ref))
    val deps_dir = String.substring (points, 0, size points - size ".points") ^ ".deps"
    val dir = OS.FileSys.openDir deps_dir
    val deps = deps_dir ^ "/" ^ valOf (OS.FileSys.readDir dir) ^ "/deps_loaded.save"
    val parent = valOf (PolyML.SaveState.showParent deps)
    val here = OS.FileSys.getDir () ^ "/"
    val copy = here ^ String.implode (List.tabulate (size parent - size here, fn _ => #"x"))
  in
    OS.FileSys.closeDir dir;
    OS.Process.system
      ("cp " ^ parent ^ " " ^ copy ^ " && cp " ^ deps ^ " " ^ deps ^ ".forged && " ^
       "OLD=" ^ parent ^ " NEW=" ^ copy ^ " perl -0777 -i -pe 's/\\Q$ENV{OLD}\\E/$ENV{NEW}/g' " ^ deps ^ ".forged && " ^
       "mv " ^ deps ^ ".forged " ^ deps)
  end;

val _ = export_theory();
SML

cat > "$project/src/TScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "T";

Theorem forged_handle:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("printf 'holbuild probe-point\tfamily=x\tpoint=../x\tgen=00\tstate=saved\n' >> " ^
   #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^ "/handles");

val _ = export_theory();
SML

cat > "$project/src/RenamedScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Renamed";

Theorem renamed_point:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("sed -i 's/\tpoint=[0-9a-f]*/\tpoint=" ^ String.implode (List.tabulate (64, fn _ => #"a")) ^ "/' " ^
   #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^ "/handles");

val _ = export_theory();
SML

cat > "$project/src/GoneScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Gone";

Theorem gone_points:
  T
Proof
  cheat
QED

val _ = OS.Process.system ("rm -rf " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)));

val _ = export_theory();
SML

points_dir_sml='#points_dir (valOf (!HolbuildProbePoints.config_ref))'
cat > "$project/src/RetheoryScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Retheory";

Theorem other_theory:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("sed -i 's/\\ttheory=[^\\t]*/\\ttheory=Other/' " ^ $points_dir_sml ^ "/handles");

val _ = export_theory();
SML

cat > "$tmpdir/forge.py" <<'PY'
import hashlib, re, sys

def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()

def unescape(text):
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t", "r": "\r", "\\": "\\"}.get(m.group(1), m.group(0)), text)

path = sys.argv[1]
names = ["deps", "file", "kind", "decl", "decl_start", "path", "span", "visit", "goals"]
lines = []
for line in open(path).read().split("\n"):
    if not line:
        continue
    head, *fields = line.split("\t")
    pairs = [field.split("=", 1) for field in fields]
    value = dict(pairs)
    if sys.argv[2] == "goal":
        value["goal"] += "\\q"
    elif sys.argv[2] == "cr":
        value["goal"] += "\r"
    elif sys.argv[2] == "span":
        value["span"] = "0-80"
    elif sys.argv[2] != "blank":
        value["path"] = "" if sys.argv[2] == "empty" else value["path"] + "/try"
    value["point"] = sha("\n".join([value[n] for n in names] + [sha(unescape(value["goal"])), value["runtime"]]))
    lines.append("\t".join([head] + [k + "=" + value[k] for k, _ in pairs]))
open(path, "w").write("\n".join(lines) + ("\n\n" if sys.argv[2] == "blank" else "\n"))
PY

for forged in BadPath:try EmptyPath:empty BadGoal:goal RawCr:cr Blank:blank SpanPast:span; do
cat > "$project/src/${forged%%:*}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "${forged%%:*}";

Theorem bad_path:
  T
Proof
  cheat
QED

val _ = OS.Process.system ("python3 -I $tmpdir/forge.py " ^ $points_dir_sml ^ "/handles ${forged#*:}");

val _ = export_theory();
SML
done

cat > "$project/src/JunkScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Junk";

Theorem junk_line:
  T
Proof
  cheat
QED

val _ = OS.Process.system ("echo junk >> " ^ $points_dir_sml ^ "/handles");

val _ = export_theory();
SML

cat > "$project/src/LinkedScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Linked";

Theorem linked_handles:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("cd " ^ $points_dir_sml ^ " && mv handles handles.real && ln -s handles.real handles");

val _ = export_theory();
SML

cat > "$project/src/DanglingScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Dangling";

Theorem dangling_handles:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("rm -f " ^ $points_dir_sml ^ "/handles && ln -s /nonexistent " ^ $points_dir_sml ^ "/handles");

val _ = export_theory();
SML

cat > "$project/src/VScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "V";

Theorem orphan_state:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("touch " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^ "/orphan.save");

val _ = export_theory();
SML

cat > "$project/src/PScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "P";

Theorem swapped:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("for f in " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^
   "/*.save; do rm -f $f; ln -s /etc/hostname $f; done");

val _ = export_theory();
SML

cat > "$project/src/JScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "J";

Theorem linked_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system "rm -f holbuild-build.log && ln -s /dev/null holbuild-build.log";

val _ = export_theory();
SML

cat > "$project/src/WScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "W";

Theorem removed_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system "rm -f holbuild-build.log";

val _ = export_theory();
SML

cat > "$project/src/PipeScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Pipe";

Theorem fifo_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system "rm -f holbuild-build.log && mkfifo holbuild-build.log";

val _ = export_theory();
SML

cat > "$project/src/PipeRoScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "PipeRo";

Theorem fifo_ro_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system "rm -f holbuild-build.log && mkfifo holbuild-build.log && chmod a-w .";

val _ = export_theory();
SML

cat > "$project/src/DirScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Dir";

Theorem dir_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system "rm -f holbuild-build.log && mkdir holbuild-build.log && echo x > holbuild-build.log/inner";

val _ = export_theory();
SML

cat > "$project/src/XScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "X";

Theorem swapped_log:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  "printf 'holbuild probe-points:\\nholbuild probe-point\\tdecl=forged\\nholbuild probe-points-end\\n' > other.log && mv other.log holbuild-build.log";

val _ = export_theory();
SML

cat > "$project/src/YScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Y";

val _ = OS.Process.system "rm -f holbuild-build.log";

Theorem removed_then_failed:
  F
Proof
  cheat THEN ACCEPT_TAC TRUTH
QED

val _ = export_theory();
SML

cat > "$project/src/UScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "U";

Theorem fifo_handles:
  T
Proof
  cheat
QED

val _ = OS.Process.system
  ("rm -f " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^ "/handles && mkfifo " ^
   #points_dir (valOf (!HolbuildProbePoints.config_ref)) ^ "/handles");

val _ = export_theory();
SML

cat > "$project/src/MScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "M";

Theorem first_hole:
  T /\ T
Proof
  conj_tac >- cheat >- simp[]
QED

Theorem second_hole:
  T /\ T
Proof
  conj_tac >- simp[] >- cheat
QED

Theorem plain:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/IScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "I";

val cheat = FAIL_TAC "rebound cheat";

Theorem rebound_step:
  T
Proof
  cheat
QED

Theorem rebound:
  T
Proof
  SUBGOAL_THEN ``T`` (fn th => cheat)
  >- simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/KScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "K";

val _ = OS.Process.system ("chmod a-w " ^ #points_dir (valOf (!HolbuildProbePoints.config_ref)));

Theorem lost_save:
  T /\ T
Proof
  TRY (conj_tac >> cheat)
QED

val _ = export_theory();
SML

cat > "$project/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "B";

val counter = ref 0;

Theorem ref_then_fail[simp]:
  T
Proof
  (fn g => (counter := 1; NO_TAC g))
QED

val _ = export_theory();
SML

cat > "$project/src/CScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "C";

val seed = ref (valOf (OS.Process.getEnv "PROBE_SEED"));

Theorem seeded:
  T
Proof
  cheat
QED

val _ = export_theory();
SML

cat > "$project/src/DScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "D";

Theorem timed_out:
  T
Proof
  TRY (fn g => let fun loop (n : int) = loop (n + 1) in loop 0 end)
  >> simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/FScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "F";

Theorem choice_fails:
  T /\ T
Proof
  (conj_tac >> NO_TAC) ORELSE (conj_tac >> NO_TAC)
QED

val _ = export_theory();
SML

cat > "$project/src/EScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "E";

Theorem timed_changed:
  T /\ T
Proof
  TRY (conj_tac >> (fn g => let fun loop (n : int) = loop (n + 1) in loop 0 end))
  >> simp[]
QED

val _ = export_theory();
SML

build() {
  local log=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" build "$@") >"$log" 2>&1
}

handles() { grep -aP '^holbuild probe-point\t' "$1" || true; }
handle_of() { handles "$1" | grep -aP "\tdecl=$2\t"; }
# The one failing point of a proof that fails once.
failed_of() { [[ $(handle_of "$1" "$2" | grep -acP "\tkind=failed\t") == 1 ]] && handle_of "$1" "$2" | grep -aP "\tkind=failed\t"; }
field() { tr '\t' '\n' <<<"$1" | sed -n "s/^$2=//p"; }
generation_file() { echo "$store/$(field "$1" family)/$(field "$1" point).$(field "$1" gen).gen"; }
own_state() { sed -n '1s/^state //p' "$(generation_file "$1")"; }

# Prints EXPR of the ML state the handle's generation holds, loaded as a
# hierarchy from the store.
state_value() {
  local file chain script=$tmpdir/state-value.sml
  file=$(generation_file "$1")
  chain=$(grep '^state ' "$file" | cut -d' ' -f2 | tac | while read -r sha; do
    printf '"%s", ' "$(dirname "$file")/$sha"
  done)
  echo "PolyML.SaveState.loadHierarchy [${chain%, }]; print ($2);" > "$script"
  (cd "$project" && "$HOLBUILD_BIN" run "$script") 2>&1 | tail -n 1
}

# Unmarked: no handle, no state.
build "$tmpdir/unmarked.log" ATheory
require_no_grep 'probe-point' "$tmpdir/unmarked.log"
[[ -z $(find "$store" -name '*.gen' 2>/dev/null) ]] || { echo "unmarked build kept a point state" >&2; exit 1; }

# Marked: every hole has a handle.
build "$tmpdir/marked.log" --force --probes-may-follow ATheory
marked=$tmpdir/marked.log

step=$(handle_of "$marked" step_hole)
[[ $(field "$step" kind) == hole && $(field "$step" state) == saved && -z $(field "$step" note) ]]
[[ $(field "$step" goals) == 1 && $(field "$step" visit) == 1 ]]
[[ -n $(own_state "$step") ]]

# A hole inside a tactic the plan does not split has a handle and no state.
unsplit=$(handle_of "$marked" unsplit_hole)
[[ $(field "$unsplit" kind) == hole && $(field "$unsplit" state) == none && $(field "$unsplit" note) == nested ]]
[[ ! -e $(generation_file "$unsplit") ]]

# Two holes on alternate branches of one tactic each name their own cheat.
[[ $(handle_of "$marked" alternates | wc -l) == 2 ]]
[[ $(handle_of "$marked" alternates | while read -r line; do field "$line" span; done | sort -u | wc -l) == 2 ]]

# A position applied twice has a handle per visit.
[[ $(handle_of "$marked" revisited | while read -r line; do field "$line" visit; done | tr '\n' ' ') == "1 2 " ]]
[[ $(handle_of "$marked" revisited | while read -r line; do field "$line" point; done | sort -u | wc -l) == 2 ]]

# A hole in a list tactic, which the plan builds its own text for, is reached
# on every goal; one in a proof inside local, whose tactics are built in its
# scope, is left as it is and the proof still checks.
[[ $(handle_of "$marked" listed_holes | wc -l) == 2 ]]
[[ $(handle_of "$marked" listed_holes | while read -r line; do field "$line" note; done | sort -u) == nested ]]
[[ $(handle_of "$marked" listed_holes | while read -r line; do field "$line" goals; done | sort -u) == 1 ]]
[[ -z $(handle_of "$marked" in_local) ]]

# A hole is reported for the goals its step applies to, not the tail goals
# beside them, and once per visit of the step.
[[ $(field "$(handle_of "$marked" tail_hole)" goals) == 1 ]]
all_goals=$(handle_of "$marked" all_goals_hole)
[[ $(field "$all_goals" goals) == 2 && $(field "$all_goals" state) == saved ]]
[[ $(handle_of "$marked" all_goals_hole | wc -l) == 1 ]]

# A proof that binds the name cheat has no hole and still checks.
[[ -z $(handle_of "$marked" binds_cheat) ]]
[[ -z $(handle_of "$marked" binds_list) ]]
[[ -z $(handle_of "$marked" opens_cheat) && -z $(handle_of "$marked" commented_binder) ]]
[[ -z $(handle_of "$marked" qualified_binder) && -z $(handle_of "$marked" selector_label) ]]

# An `open` inside a string is no structure opened: the hole there still has
# its handle.
[[ $(field "$(handle_of "$marked" string_open)" kind) == hole ]]

# A hole is judged by where `cheat` stands: in an expression it is a hole even
# beside `=`, a pattern with operators in it binds it, and a string gap does
# not hide the hole after it.
[[ -z $(handle_of "$marked" record_binder) && -z $(handle_of "$marked" record_type) ]]
[[ -z $(handle_of "$marked" record_shorthand) ]]
[[ -z $(handle_of "$marked" type_named_cheat) ]]
[[ -z $(handle_of "$marked" type_decl) && -z $(handle_of "$marked" numeric_label) ]]
[[ -z $(handle_of "$marked" exception_decl) && -z $(handle_of "$marked" datatype_decl) && -z $(handle_of "$marked" op_exception_decl) && -z $(handle_of "$marked" and_after_type) ]]
[[ -z $(handle_of "$marked" parameterized_type_decl) ]]
[[ $(field "$(handle_of "$marked" datatype_record_arg)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" op_cheat)" kind) == hole ]]
[[ $(handle_of "$marked" type_rhs_hole | wc -l) == 1 ]]
[[ $(field "$(handle_of "$marked" type_and_hole)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" postfix_type_hole)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" infix_after_type)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" paren_type_hole)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" paren_type_datatype)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" record_type_val)" kind) == hole ]]
[[ -z $(handle_of "$marked" datatype_first_constructor) ]]
[[ $(field "$(handle_of "$marked" datatype_replication)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" nonfix_cheat)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" op_infix)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" type_variable_argument)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" product_then_name)" kind) == hole ]]
[[ $(field "$(handle_of "$marked" char_then_hole)" kind) == hole ]]
[[ $(handle_of "$marked" built_hole | wc -l) == 1 ]]
[[ $(field "$(handle_of "$marked" built_hole)" path) == step:1 ]]
[[ $(field "$(handle_of "$marked" type_variable_named_cheat)" kind) == hole ]]
[[ $(handle_of "$marked" cond_hole | wc -l) == 1 ]]
[[ -z $(handle_of "$marked" pattern_ops) ]]
[[ $(field "$(handle_of "$marked" string_gap)" kind) == hole ]]

# A failure that a TRY recovers is no failing step of the proof.
[[ -z $(handle_of "$marked" recovered) ]]

# A step of a combinator that recovers is no point either.
[[ -z $(handle_of "$marked" recovered_select) ]]

# The log ends with a block holding the handles, for a log cut to keep.
block() { awk '/^holbuild probe-points:$/ {b = 1; next} /^holbuild probe-points-end$/ {b = 0} b' "$1"; }
log=$project/.holbuild/logs/current/probe-points/ATheory/build.log
[[ $(tail -n 1 "$log") == "holbuild probe-points-end" ]]
[[ $(block "$log") == "$(handles "$marked")" ]]

# A step hole in a proof with attributes has a state.
attributed=$(handle_of "$marked" attributed)
[[ $(field "$attributed" state) == saved && -n $(own_state "$attributed") ]]
[[ $(field "$(handle_of "$marked" commented_hole)" state) == saved ]]

# The same source in the same run state is one generation of the point and
# adds no stored state.
gens() { find "$store" -name '*.gen' | wc -l; }
before=$(gens)
build "$tmpdir/marked2.log" --force --probes-may-follow ATheory
step2=$(handle_of "$tmpdir/marked2.log" step_hole)
[[ $(field "$step" point) == "$(field "$step2" point)" && $(field "$step" gen) == "$(field "$step2" gen)" ]]
[[ $(gens) == "$before" ]]
[[ $(state_value "$step" 'Theory.current_theory ()') == A ]]

# A different run state of an unchanged source is a second generation of the
# point, and each generation loads its own state.
PROBE_SEED=one build "$tmpdir/c1.log" --probes-may-follow CTheory
PROBE_SEED=one build "$tmpdir/c2.log" --force --probes-may-follow CTheory
PROBE_SEED=two build "$tmpdir/c3.log" --force --probes-may-follow CTheory
seeded() { handle_of "$tmpdir/c$1.log" seeded; }
[[ $(field "$(seeded 1)" point) == "$(field "$(seeded 2)" point)" && $(field "$(seeded 1)" point) == "$(field "$(seeded 3)" point)" ]]
[[ $(field "$(seeded 1)" gen) == "$(field "$(seeded 2)" gen)" && $(field "$(seeded 1)" gen) != "$(field "$(seeded 3)" gen)" ]]
[[ $(find "$store" -name "$(field "$(seeded 1)" point).*.gen" | wc -l) == 2 ]]
[[ $(state_value "$(seeded 1)" '!seed') == one && $(state_value "$(seeded 3)" '!seed') == two ]]

# A state still loads after the build passed and the file was checked again
# in an edited copy.
cat >> "$project/src/AScript.sml" <<'SML'

Theorem extra:
  T
Proof
  simp[]
QED
SML
build "$tmpdir/edited.log" --force --probes-may-follow ATheory
edited=$(handle_of "$tmpdir/edited.log" step_hole)
[[ $(field "$edited" family) != "$(field "$step" family)" && -n $(own_state "$edited") ]]
[[ $(state_value "$step" 'Theory.current_theory ()') == A && $(state_value "$edited" 'Theory.current_theory ()') == A ]]

# A failing step has a state whatever its proof's attributes, and the state
# holds the ML effects of the steps before the failure.
build "$tmpdir/b.log" --probes-may-follow BTheory && { echo "expected a failure" >&2; exit 1; }
failed=$(handles "$tmpdir/b.log" | head -n 1)
[[ $(field "$failed" kind) == failed && $(field "$failed" state) == saved ]]
[[ $(state_value "$failed" 'Int.toString (!counter)') == 1 ]]

# A structural step that leaves its goals open is a failing step with a state.
build "$tmpdir/l.log" --probes-may-follow LTheory && { echo "expected a failure" >&2; exit 1; }
opened=$(failed_of "$tmpdir/l.log" open_select)
[[ $(field "$opened" kind) == failed && $(field "$opened" state) == saved && -n $(own_state "$opened") ]]
[[ $(field "$opened" note) == after-failure ]]

# A selector that matches no goal, and a leaf whose tactic cannot be
# constructed, are failing steps too.
build "$tmpdir/n.log" --probes-may-follow NTheory && { echo "expected a failure" >&2; exit 1; }
unmatched=$(failed_of "$tmpdir/n.log" no_match)
[[ $(field "$unmatched" kind) == failed && $(field "$unmatched" state) == saved ]]
[[ $(field "$unmatched" path) == step:1 && -z $(field "$unmatched" note) ]]
build "$tmpdir/o.log" --probes-may-follow OTheory && { echo "expected a failure" >&2; exit 1; }
unbuilt=$(failed_of "$tmpdir/o.log" bad_arg)
[[ $(field "$unbuilt" kind) == failed && $(field "$unbuilt" note) == construction && $(field "$unbuilt" state) == saved ]]

# A proof that ends with goals open is a failing point too, after its last step.
build "$tmpdir/fin.log" --probes-may-follow FinTheory && { echo "expected a failure" >&2; exit 1; }
unfinished=$(failed_of "$tmpdir/fin.log" unfinished)
[[ $(field "$unfinished" kind) == failed && $(field "$unfinished" note) == after-failure && $(field "$unfinished" state) == saved ]]
[[ $(field "$unfinished" path) == step:0 && -n $(field "$unfinished" span) ]]

# A leaf nested in a selector that cannot be constructed names its own position.
build "$tmpdir/r.log" --probes-may-follow RTheory && { echo "expected a failure" >&2; exit 1; }
nested=$(failed_of "$tmpdir/r.log" nested_arg)
[[ $(field "$nested" kind) == failed && $(field "$nested" note) == construction ]]
[[ $(field "$nested" path) == step:2/select/step:0 && $(field "$nested" state) == saved ]]

# A state under a directory the script replaced with a link out of the tree is
# not stored.
build "$tmpdir/q.log" --probes-may-follow QTheory && { echo "expected a moved points directory to fail the build" >&2; exit 1; }
grep -q 'not a regular file of the checkpoint tree' "$tmpdir/q.log"
require_no_grep '^holbuild probe-point' "$tmpdir/q.log"

# A deps heap the script replaced with one that has another parent is not
# followed to it, and a handle the script wrote is not trusted.
build "$tmpdir/s.log" --probes-may-follow STheory && { echo "expected a forged parent to fail the build" >&2; exit 1; }
grep -q 'deps heap has a parent other than the base state' "$tmpdir/s.log"
require_no_grep '^holbuild probe-point' "$tmpdir/s.log"
build "$tmpdir/t.log" --probes-may-follow TTheory && { echo "expected a forged handle to fail the build" >&2; exit 1; }
grep -q 'not one the runtime could have written' "$tmpdir/t.log"
require_no_grep '^holbuild probe-point' "$tmpdir/t.log"
build "$tmpdir/renamed.log" --probes-may-follow RenamedTheory && { echo "expected a handle with another point name to fail the build" >&2; exit 1; }
grep -q 'not one the runtime could have written' "$tmpdir/renamed.log"
for case in Retheory:retheory Junk:junk Dangling:dangling Linked:linked BadPath:badpath EmptyPath:emptypath BadGoal:badgoal RawCr:rawcr Blank:blank SpanPast:spanpast; do
  build "$tmpdir/${case#*:}.log" --probes-may-follow "${case%%:*}Theory" && { echo "expected ${case%%:*} to fail the build" >&2; exit 1; }
  grep -q 'could have written\|no handle\|not a regular file' "$tmpdir/${case#*:}.log"
  require_no_grep '^holbuild probe-point' "$tmpdir/${case#*:}.log"
done
build "$tmpdir/gone.log" --probes-may-follow GoneTheory && { echo "expected a removed points directory to fail the build" >&2; exit 1; }
grep -q 'could not record or save a probe point' "$tmpdir/gone.log"
require_no_grep '^holbuild probe-point' "$tmpdir/gone.log"
build "$tmpdir/v.log" --probes-may-follow VTheory && { echo "expected a state no handle reports to fail the build" >&2; exit 1; }
grep -q 'a state was left that no handle reports' "$tmpdir/v.log"
require_no_grep '^holbuild probe-point' "$tmpdir/v.log"

# A handles file that is no regular file is not read.
build "$tmpdir/u.log" --probes-may-follow UTheory && { echo "expected a handles pipe to fail the build" >&2; exit 1; }
grep -q 'not a regular file' "$tmpdir/u.log"
require_no_grep '^holbuild probe-point' "$tmpdir/u.log"

# A build log the script replaced with a link, or removed, fails the build.
build "$tmpdir/j.log" --probes-may-follow JTheory && { echo "expected a replaced log to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/j.log"
build "$tmpdir/w.log" --probes-may-follow WTheory && { echo "expected a removed log to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/w.log"
build "$tmpdir/pipe.log" --probes-may-follow PipeTheory && { echo "expected a log replaced by a pipe to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/pipe.log"
build "$tmpdir/piperow.log" --probes-may-follow PipeRoTheory && { echo "expected a pipe in a read-only directory to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/piperow.log"
build "$tmpdir/dir.log" --probes-may-follow DirTheory && { echo "expected a log replaced by a directory to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/dir.log"
[[ -f "$project/.holbuild/logs/current/probe-points/DirTheory/build.log" ]]
grep -q 'the build log was rejected' "$project/.holbuild/logs/current/probe-points/DirTheory/build.log"
build "$tmpdir/x.log" --probes-may-follow XTheory && { echo "expected a swapped log to fail the build" >&2; exit 1; }
grep -q 'not the file the build wrote to' "$tmpdir/x.log"
require_no_grep 'forged' "$project/.holbuild/logs/current/probe-points/XTheory/build.log"
build "$tmpdir/y.log" --probes-may-follow YTheory && { echo "expected a failed proof with no log to fail the build" >&2; exit 1; }
grep -q 'not the regular file of the build' "$tmpdir/y.log"
require_no_grep '^holbuild probe-point' "$tmpdir/y.log"

# A state the script replaced with a link is not stored.
build "$tmpdir/p.log" --probes-may-follow PTheory && { echo "expected a replaced state to fail the build" >&2; exit 1; }
grep -q 'not a regular file of the checkpoint tree' "$tmpdir/p.log"
require_no_grep '^holbuild probe-point' "$tmpdir/p.log"

# Points in several theorems of one file, whose context saves the time gate
# skips, store and load: no state hangs under another.
HOLBUILD_CHECKPOINT_EVERY_CONTEXT=0 build "$tmpdir/m.log" --probes-may-follow MTheory
[[ $(handles "$tmpdir/m.log" | wc -l) == 2 ]]
for name in first_hole second_hole; do
  [[ $(state_value "$(handle_of "$tmpdir/m.log" "$name")" 'Theory.current_theory ()') == M ]]
done

# A JSON build that echoes child logs prints each handle once.
(cd "$project" && HOLBUILD_ECHO_CHILD_LOGS=1 "$HOLBUILD_BIN" --json build --force --probes-may-follow MTheory) >"$tmpdir/mj.log" 2>&1
[[ $(grep -ac 'decl=first_hole' "$tmpdir/mj.log") == 1 ]]

# A timeout inside TRY saves at the outer combinator, and the handle says so.
build "$tmpdir/d.log" --probes-may-follow --tactic-timeout 0.5 DTheory && { echo "expected a failure" >&2; exit 1; }
timed=$(handle_of "$tmpdir/d.log" timed_out | head -n 1)
[[ $(field "$timed" state) == saved && $(field "$timed" note) == outer-combinator ]]

# The handle keeps the point of the failed step; the state holds the outer
# combinator's goal, from which a replay starts.
build "$tmpdir/e.log" --probes-may-follow --tactic-timeout 0.5 ETheory && { echo "expected a failure" >&2; exit 1; }
changed=$(handle_of "$tmpdir/e.log" timed_changed | head -n 1)
[[ $(field "$changed" note) == outer-combinator && $(field "$changed" goals) == 2 ]]
[[ $(state_value "$changed" 'Int.toString (length (#goals (valOf (HolbuildProbePoints.saved_point ()))))') == 1 ]]
[[ $(state_value "$changed" 'String.substring (#application (valOf (HolbuildProbePoints.saved_point ())), 0, 3)') == try ]]

# When every alternative of an ORELSE fails, the handle is the last
# alternative's failing step and the state is where the choice started.
build "$tmpdir/f.log" --probes-may-follow FTheory && { echo "expected a failure" >&2; exit 1; }
chosen=$(handle_of "$tmpdir/f.log" choice_fails | head -n 1)
[[ $(field "$chosen" note) == outer-combinator && $(field "$chosen" goals) == 2 ]]
[[ $(state_value "$chosen" 'Int.toString (length (#goals (valOf (HolbuildProbePoints.saved_point ()))))') == 1 ]]
[[ $(state_value "$chosen" 'Bool.toString (String.isSubstring "conj_tac" (#application (valOf (HolbuildProbePoints.saved_point ()))))') == true ]]

# A cheat the script rebinds outside the proof keeps the meaning it has there.
build "$tmpdir/i.log" --probes-may-follow ITheory && { echo "expected the rebound cheat to fail the build" >&2; exit 1; }
grep -q 'rebound cheat' "$tmpdir/i.log"

# A hole whose rebound cheat then fails is a point, and the failure of its own
# step another, each with its own state.
rebound_points=$(handle_of "$tmpdir/i.log" rebound_step)
[[ $(wc -l <<<"$rebound_points") == 2 ]]
rebound_hole=$(grep -aP '\tkind=hole\t' <<<"$rebound_points")
rebound_failed=$(grep -aP '\tkind=failed\t' <<<"$rebound_points")
[[ $(field "$rebound_hole" point) != $(field "$rebound_failed" point) ]]
[[ -n $(own_state "$rebound_hole") && -n $(own_state "$rebound_failed") ]]
[[ $(own_state "$rebound_hole") != $(own_state "$rebound_failed") ]]

# A state that cannot be saved ends the build, even inside TRY.
build "$tmpdir/k.log" --probes-may-follow KTheory && { echo "expected a lost save to fail the build" >&2; exit 1; }
chmod -R u+w "$project/.holbuild"
grep -q 'could not record a probe point' "$tmpdir/k.log"

# A marked build that could report no point is refused.
for flag in --no-checkpoint-saves --skip-proof-steps; do
  build "$tmpdir/refused.log" --probes-may-follow "$flag" ATheory && { echo "expected $flag to be refused" >&2; exit 1; }
  grep -q -- '--probes-may-follow' "$tmpdir/refused.log"
done

# Only the build that submits a batch knows it was marked.
build "$tmpdir/refused.log" --remote-exec http://127.0.0.1:1 --attach 0123 --probes-may-follow ATheory && { echo "expected --attach to be refused" >&2; exit 1; }
grep -q -- '--probes-may-follow marks the batch it submits' "$tmpdir/refused.log"
build "$tmpdir/refused.log" --remote-exec http://127.0.0.1:1 --detach --probes-may-follow ATheory && { echo "expected --detach to be refused" >&2; exit 1; }
grep -q -- '--probes-may-follow prints the handles' "$tmpdir/refused.log"

# An impure target and one outside the proof scope are refused, not marked.
cat >> "$project/holproject.toml" <<'TOML'

[actions.GTheory]
impure = true
TOML
cat > "$project/src/GScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "G";
Theorem impure_thm:
  T
Proof
  simp[]
QED
val _ = export_theory();
SML
build "$tmpdir/impure.log" --probes-may-follow GTheory && { echo "expected an impure target to be refused" >&2; exit 1; }
grep -q 'cannot mark the impure action GTheory' "$tmpdir/impure.log"

dep=$tmpdir/dep
write_simple_project "$dep" probe-dep
cat > "$dep/src/HScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "H";
Theorem dep_thm:
  T
Proof
  cheat
QED
val _ = export_theory();
SML
dep_rev=$(init_git_repo "$dep")
cat >> "$project/holproject.toml" <<TOML

[dependencies.probe-dep]
git = "$dep"
rev = "$dep_rev"
TOML
build "$tmpdir/scope.log" --probes-may-follow HTheory && { echo "expected a target outside the proof scope to be refused" >&2; exit 1; }
grep -q 'cannot mark HTheory, outside the proof scope' "$tmpdir/scope.log"
