#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

(
  cd "$HOLBUILD_ROOT"
  "${HOLBUILD_POLY:-poly}" --error-exit --gcthreads=1 <<'SML'
use "sml/analyser/analysis_protocol.sml";
structure P = HolbuildAnalysisProtocol;
val recovered = ["boundary", "theorem", "marker", "marker", "29", "64", "64",
                 "64", "64", P.encode_proof_attrs [], "prefix", "false", ""];
val _ = if P.split (P.join recovered) = recovered then ()
        else raise Fail "recovered boundary lost its empty tactic field";
SML
) > "$tmpdir/protocol.log" 2>&1 || { cat "$tmpdir/protocol.log" >&2; exit 1; }

project=$tmpdir/project
write_simple_project "$project" analyser-response-parser

cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors arithmetic

Theorem a:
  1 + 1 = 2
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A arithmetic

Theorem b:
  2 + 2 = 4
Proof
  simp[]
QED

val _ = export_theory();
SML

first_timing=$tmpdir/first.timing
(cd "$project" && HOLBUILD_TIMING_LOG="$first_timing" HOLBUILD_TIMING_DETAIL=fine "$HOLBUILD_BIN" build --dry-run BTheory) > "$tmpdir/first.log" 2>&1
require_grep $'^phase\tname=build\.inventory\.construct\tstatus=ok\tms=' "$first_timing"
require_grep $'^phase\tname=build\.plan\tstatus=ok\tms=' "$first_timing"

before_deps=$tmpdir/before-deps
after_deps=$tmpdir/after-deps
mkdir "$before_deps" "$after_deps"
cp "$project/.holbuild/obj/src/"*.deps "$before_deps/"
rm "$project/.holbuild/obj/src/"*.deps

(cd "$project" && "$HOLBUILD_BIN" build --dry-run BTheory) > "$tmpdir/second.log" 2>&1
cp "$project/.holbuild/obj/src/"*.deps "$after_deps/"
diff -ru "$before_deps" "$after_deps"

(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/build.log" 2>&1
noop_json=$tmpdir/noop.json
(cd "$project" && "$HOLBUILD_BIN" --json build BTheory) > "$noop_json" 2>&1
python3 - <<PY
import json
from pathlib import Path
events = [json.loads(line) for line in Path("$noop_json").read_text().splitlines() if line.startswith("{")]
finished = [event for event in events if event.get("event") == "build_finished"]
if not finished:
    raise SystemExit("no build_finished event in no-op log")
event = finished[-1]
if event.get("built") != 0 or event.get("from_cache") != 0 or event.get("unchanged") != 2:
    raise SystemExit(f"no-op counts were not 0 built / 0 restored / 2 unchanged: {event}")
PY
