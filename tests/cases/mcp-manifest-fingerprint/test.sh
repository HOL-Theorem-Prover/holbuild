#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)

# The [mcp] table is not a build input: adding it or changing a limit must
# leave the plan fingerprint as it was, while a build setting such as
# tactic_timeout keeps changing it. holbuild names each plan record file after
# the fingerprint, so the names under .holbuild/plan are the observable.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpfingerprint
cp "$project/holproject.toml" "$tmpdir/manifest.pristine"
mkdir -p "$project/src"
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;

val _ = new_theory "A";

val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);

val _ = export_theory();
SML

plan_names() {
  (cd "$project" && "$HOLBUILD_BIN" build > "$tmpdir/build.out" 2>&1) || {
    cat "$tmpdir/build.out" >&2
    exit 1
  }
  ls "$project/.holbuild/plan" | sort > "$1"
  test -s "$1" || { echo "no plan record was written" >&2; exit 1; }
}

plan_names "$tmpdir/plan-absent"
plan_names "$tmpdir/plan-absent-again"
cmp "$tmpdir/plan-absent" "$tmpdir/plan-absent-again"

with_mcp() {
  cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
  cat >> "$project/holproject.toml" <<TOML

[mcp]
max_workers = $1
TOML
}

with_mcp 1
plan_names "$tmpdir/plan-mcp-1"
cmp "$tmpdir/plan-absent" "$tmpdir/plan-mcp-1" || {
  echo "adding [mcp] changed the plan fingerprint:" >&2
  diff "$tmpdir/plan-absent" "$tmpdir/plan-mcp-1" >&2
  exit 1
}

with_mcp 3
plan_names "$tmpdir/plan-mcp-3"
cmp "$tmpdir/plan-mcp-1" "$tmpdir/plan-mcp-3" || {
  echo "changing an [mcp] limit changed the plan fingerprint:" >&2
  diff "$tmpdir/plan-mcp-1" "$tmpdir/plan-mcp-3" >&2
  exit 1
}

same_as_absent() {
  local label=$1 listing=$2
  cmp "$tmpdir/plan-absent" "$listing" || {
    echo "$label changed the plan fingerprint:" >&2
    diff "$tmpdir/plan-absent" "$listing" >&2
    exit 1
  }
}

# Every spelling of a top-level mcp key in the manifest is still no build
# input: spaced header, dotted keys, inline table, and a multiline value.
cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'

[ mcp ]
enabled = false
background.closers = [
  "simp[a,b]",
  "fs[]",
]
TOML
plan_names "$tmpdir/plan-mcp-spaced"
same_as_absent 'spaced [ mcp ] table' "$tmpdir/plan-mcp-spaced"

{ printf '%s\n' 'mcp.enabled = false'; cat "$tmpdir/manifest.pristine"; } > "$project/holproject.toml"
plan_names "$tmpdir/plan-mcp-dotted"
same_as_absent 'manifest dotted mcp key' "$tmpdir/plan-mcp-dotted"

{ printf '%s\n' 'mcp = {enabled = false}'; cat "$tmpdir/manifest.pristine"; } > "$project/holproject.toml"
plan_names "$tmpdir/plan-mcp-inline"
same_as_absent 'manifest inline mcp table' "$tmpdir/plan-mcp-inline"

# The same spellings in .holconfig.toml leave the fingerprint alone.
cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
for spelling in header dotted inline multiline; do
  case $spelling in
    header)
      cat > "$project/.holconfig.toml" <<'TOML'
[ mcp ]
enabled = false
TOML
      ;;
    dotted)
      cat > "$project/.holconfig.toml" <<'TOML'
mcp.enabled = false
mcp.max_workers = 1
TOML
      ;;
    inline)
      cat > "$project/.holconfig.toml" <<'TOML'
mcp = {enabled = false}
TOML
      ;;
    multiline)
      cat > "$project/.holconfig.toml" <<'TOML'
mcp.background.closers = [
  "simp[a,b]",
  "fs[]",
]
TOML
      ;;
  esac
  plan_names "$tmpdir/plan-local-$spelling"
  same_as_absent ".holconfig.toml $spelling mcp key" "$tmpdir/plan-local-$spelling"
done
rm -f "$project/.holconfig.toml"

# text_without_mcp strips only top-level mcp keys and is identity on a
# manifest without them; mcpfoo is a different key, and multiline values
# (strings containing a [mcp] line, arrays with commas) keep their neighbours.
cat > "$tmpdir/stripper-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure C = HolbuildMcpConfig;
fun check label condition =
  if condition then () else raise Fail ("text_without_mcp: " ^ label);
fun contains needle haystack = String.isSubstring needle haystack;
val plain = "[holbuild]\nschema = 2\n\n[build]\nmembers = [\n  \"src\",\n]\n";
val _ = check "a manifest without mcp keys is unchanged" (C.text_without_mcp plain = plain);
val other = "[holbuild]\nschema = 2\nmcpfoo = 1\n\n[mcpfoo]\nx = 1\n\n[build]\nmembers = [\"src\"]\n";
val _ = check "mcpfoo keys are not stripped" (C.text_without_mcp other = other);
val spaced = "[holbuild]\nschema = 2\n\n[ mcp ]\nenabled = false\n\n[build]\nmembers = [\"src\"]\n";
val spaced' = C.text_without_mcp spaced;
val _ = check "spaced [ mcp ] is stripped" (not (contains "enabled" spaced'));
val _ = check "content after spaced [ mcp ] is kept" (contains "[build]" spaced' andalso contains "members = [\"src\"]" spaced');
val dotted = "mcp.enabled = false\nmcp.max_workers = 1\n[holbuild]\nschema = 2\n";
val dotted' = C.text_without_mcp dotted;
val _ = check "dotted mcp keys are stripped" (not (contains "mcp.enabled" dotted') andalso not (contains "max_workers" dotted'));
val _ = check "content after dotted mcp keys is kept" (contains "[holbuild]" dotted');
val inline = "mcp = {enabled = false}\n[holbuild]\nschema = 2\n";
val inline' = C.text_without_mcp inline;
val _ = check "inline mcp table is stripped" (not (contains "enabled" inline'));
val _ = check "content after inline mcp table is kept" (contains "[holbuild]" inline');
val multiline_mcp =
  "mcp.background.closers = [\n  \"simp[a,b]\",\n  \"fs[]\",\n]\n[holbuild]\nschema = 2\n";
val multiline_mcp' = C.text_without_mcp multiline_mcp;
val _ = check "multiline mcp array is stripped completely"
  (not (contains "simp[a,b]" multiline_mcp') andalso not (contains "closers" multiline_mcp'));
val _ = check "content after a multiline mcp array is kept" (contains "[holbuild]" multiline_mcp');
val tricky =
  "[holbuild]\nschema = 2\n" ^
  "note = \"\"\"\n[mcp]\nnot a table\n\"\"\"\n" ^
  "mcpfoo = 1\n" ^
  "[build]\nmembers = [\"src\"]\n";
val _ = check "mcp keys inside another value and mcpfoo are not stripped" (C.text_without_mcp tricky = tricky);
val before_mcp =
  "note = \"\"\"\n[mcp]\nnot a header\n\"\"\"\n" ^
  "mcp.enabled = false\n" ^
  "[holbuild]\nschema = 2\n" ^
  "[build]\nmembers = [\"src\"]\n";
val before_mcp' = C.text_without_mcp before_mcp;
val _ = check "a multiline value before mcp is kept and only the mcp key goes"
  (contains "note = \"\"\"" before_mcp' andalso contains "not a header" before_mcp' andalso
   not (contains "mcp.enabled" before_mcp') andalso contains "members = [\"src\"]" before_mcp');
val after_mcp =
  "[ mcp ]\nenabled = false\n\n[other]\n" ^
  "note = \"\"\"\n[mcp]\ninside a string\n\"\"\"\n" ^
  "[build]\nmembers = [\n  \"src\",\n]\n";
val after_mcp' = C.text_without_mcp after_mcp;
val _ = check "a multiline value after the mcp table keeps its content"
  (not (contains "enabled = false" after_mcp') andalso
   contains "note = \"\"\"" after_mcp' andalso contains "inside a string" after_mcp' andalso
   contains "members = [" after_mcp');
SML
(cd "$ROOT" && "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/stripper-test.sml") > "$tmpdir/stripper-test.log" 2>&1 || {
  cat "$tmpdir/stripper-test.log" >&2
  exit 1
}

cp "$tmpdir/manifest.pristine" "$project/holproject.toml"
sed -i.bak 's/^members = \["src"\]$/members = ["src"]\ntactic_timeout = 77/' "$project/holproject.toml"
rm -f "$project/holproject.toml.bak"
plan_names "$tmpdir/plan-timeout"
if cmp -s "$tmpdir/plan-absent" "$tmpdir/plan-timeout"; then
  echo "changing tactic_timeout did not change the plan fingerprint" >&2
  exit 1
fi

echo "mcp-manifest-fingerprint: ok"
