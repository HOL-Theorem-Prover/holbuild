#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" runtime-hygiene-test

cat > "$project/src/HygieneScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Hygiene";
val hygiene_thm = store_thm("hygiene_thm", ``T``, simp[]);
val _ = export_theory();

val load = fn _ => raise Fail "shadowed load";
val use = fn _ => raise Fail "shadowed use";
val print = fn _ => raise Fail "shadowed print";
val length = fn _ => 0;
val size = 0;
SML

(cd "$project" && "$HOLBUILD_BIN" build HygieneTheory) > "$tmpdir/build.log" 2>&1

# The start file runs after project's libraries have loaded.
cat > "$project/src/ShadowSize.sml" <<'SML'
val size = 64;
datatype script_stage = phrase | reader;
structure String = struct open String val size = 64 end;
structure ShadowSize = struct end;
SML
cat > "$project/src/ShadowClientScript.sml" <<'SML'
Theory ShadowClient
Ancestors bool

open ShadowSize;
SML

(cd "$project" && "$HOLBUILD_BIN" --json build ShadowClientTheory) > "$tmpdir/json-build.log" 2>&1
require_file "$project/.holbuild/obj/src/ShadowClientTheory.dat"

# A project library can shadow the interrupt structures before script start.
cat >> "$project/src/ShadowSize.sml" <<'SML'
structure Portable = struct val pack = 1 end;
structure Thread = struct val pack = 1 end;
SML
(cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints --force ShadowClientTheory) > "$tmpdir/interrupt-build.log" 2>&1
require_file "$project/.holbuild/obj/src/ShadowClientTheory.dat"
sed -i '/^structure \(Portable\|Thread\) = struct val pack = 1 end;$/d' "$project/src/ShadowSize.sml"

# Avoid the checkpoint runtime's own Position dependency in this case.
cat >> "$project/src/ShadowSize.sml" <<'SML'
structure Position = struct open Position val toString = 64 end;
SML
(cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints --force ShadowClientTheory) > "$tmpdir/position-build.log" 2>&1

cat >> "$project/src/ShadowSize.sml" <<'SML'
val () = PolyML.addPrettyPrinter (fn _ => fn _ => fn (n : IntInf.int) =>
  PolyML.PrettyString ("0x" ^ IntInf.fmt StringCvt.HEX n));
structure OriginalFeedback = Feedback;
structure Feedback = struct end;
SML
cat > "$project/src/BadDefinitionScript.sml" <<'SML'
Theory BadDefinition
Ancestors arithmetic

open ShadowSize;

Definition malformed_def:
  malformed (n:num) = < n
End
SML
require_bad_definition() {
  local output=$1
  if (cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints BadDefinitionTheory) > "$output"; then
    echo "expected BadDefinitionTheory build to fail" >&2
    exit 1
  fi
  require_grep '^{"event":"error".*"kind":"child_failure"' "$output"
}
require_bad_definition "$tmpdir/definition.jsonl"

cat >> "$project/src/ShadowSize.sml" <<'SML'
structure HolKernel = struct open HolKernel val ERR_outstream = ref (fn (_ : int) => ()) end;
structure Feedback = OriginalFeedback;
datatype shadow_fail = Fail of int;
structure Option = struct open Option val app = 64 end;
type unit = int;
structure TextIO = struct open TextIO val openString = 64 end;
SML
require_bad_definition "$tmpdir/definition-fallback.jsonl"

cat >> "$project/src/ShadowSize.sml" <<'SML'
exception ShadowRemove;
structure OS = struct
  open OS
  structure FileSys = struct
    open FileSys
    fun remove path =
      if String.isSuffix "/holbuild-script-error" path then raise ShadowRemove else remove path
  end
end;
exception ShadowConcat;
val original_concat = op ^;
val op ^ = fn (_, "") => raise ShadowConcat | pair => original_concat pair;
SML
cat >> "$project/src/ShadowClientScript.sml" <<'SML'
val _ = Feedback.output_ERR (Feedback.exn_to_string (mk_HOL_ERR "ShadowClient" "probe" "handled diagnostic"));
SML
(cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints --force ShadowClientTheory) > "$tmpdir/cleanup-build.log" 2>&1

cat >> "$project/src/ShadowSize.sml" <<'SML'
structure String = struct open String type string = int end;
SML
require_bad_definition "$tmpdir/definition-string.jsonl"

cat >> "$project/src/ShadowSize.sml" <<'SML'
infix run;
exception ShadowFileSize;
structure OS = struct
  open OS
  structure FileSys = struct open FileSys fun fileSize _ = raise ShadowFileSize end
end;
SML
if (cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints BadDefinitionTheory) > "$tmpdir/offset-error.jsonl"; then
  echo "expected BadDefinitionTheory build to fail" >&2
  exit 1
fi
require_grep '^{"event":"error".*Don.t expect to find a <' "$tmpdir/offset-error.jsonl"

cat >> "$project/src/ShadowSize.sml" <<'SML'
structure OS = struct
  open OS
  structure FileSys = struct open FileSys val fileSize = 64 end
end;
SML
(cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints --force ShadowClientTheory) > "$tmpdir/sink-build.log" 2>&1
