#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# The effective MCP configuration: built-in defaults, then the manifest's
# [mcp] table, then .holconfig.toml's [mcp] table, then --set flags. The plan
# fingerprint check at the end builds one trivial script.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" mcpconfig
cp "$project/holproject.toml" "$tmpdir/manifest.pristine"

reset_manifest() { cp "$tmpdir/manifest.pristine" "$project/holproject.toml"; }

run_config() {
  local out=$1
  shift
  if ! (cd "$project" && "$HOLBUILD_BIN" mcp config "$@") > "$out" 2>&1; then
    echo "holbuild mcp config failed for: $*" >&2
    cat "$out" >&2
    exit 1
  fi
}

expect_config_failure() {
  local out=$1
  shift
  if (cd "$project" && "$HOLBUILD_BIN" mcp config "$@") > "$out" 2> "$tmpdir/err"; then
    echo "holbuild mcp config accepted invalid config: $*" >&2
    cat "$out" >&2
    exit 1
  fi
}

expect_mcp_failure_status() {
  local out=$1
  shift
  local status=0
  (cd "$project" && "$HOLBUILD_BIN" mcp "$@") > "$out" 2> "$tmpdir/err" || status=$?
  if [[ $status -ne 1 ]]; then
    echo "holbuild mcp $* exited $status, expected 1" >&2
    cat "$out" >&2
    cat "$tmpdir/err" >&2
    exit 1
  fi
}

expect_serve_failure_status() {
  local out=$1 status=0
  (cd "$project" && printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | "$HOLBUILD_BIN" mcp serve) > "$out" 2> "$tmpdir/err" || status=$?
  if [[ $status -ne 1 ]]; then
    echo "holbuild mcp serve exited $status, expected 1" >&2
    cat "$out" >&2
    cat "$tmpdir/err" >&2
    exit 1
  fi
}

answer_has() {
  local id=$1 file=$2 pattern=$3 line
  line=$(grep -F "\"id\":$id," "$file" | head -n 1 || true)
  if [[ -z "$line" ]] || ! grep -q -- "$pattern" <<< "$line"; then
    echo "answer $id lacks '$pattern': ${line:-<missing>}" >&2
    echo "--- complete answers:" >&2
    cat "$file" >&2
    echo "--- server stderr:" >&2
    cat "$tmpdir/serve.err" >&2 || true
    exit 1
  fi
}

# --- defaults with no tables
rm -f "$project/.holconfig.toml"
run_config "$tmpdir/defaults.out"
require_grep '^enabled=true$' "$tmpdir/defaults.out"
require_grep '^tools=file,search,build,background,slow$' "$tmpdir/defaults.out"
require_grep '^start_from=checkpoint,prefix,theory$' "$tmpdir/defaults.out"
require_grep '^prefix_cheat_failed=true$' "$tmpdir/defaults.out"
require_grep '^max_output_chars=6000$' "$tmpdir/defaults.out"
require_grep '^background\.enabled=false$' "$tmpdir/defaults.out"
require_grep '^background\.when=request$' "$tmpdir/defaults.out"
require_grep '^background\.attempt_ms=5000$' "$tmpdir/defaults.out"
require_grep '^slow\.min_ms=1000$' "$tmpdir/defaults.out"

# --- the manifest's [mcp] table, with a dotted key
cat >> "$project/holproject.toml" <<'TOML'

[mcp]
background.enabled = true
TOML
run_config "$tmpdir/manifest.out"
require_grep '^background\.enabled=true$' "$tmpdir/manifest.out"

# --- .holconfig.toml overrides the manifest
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
background.enabled = false
TOML
run_config "$tmpdir/local.out"
require_grep '^background\.enabled=false$' "$tmpdir/local.out"

# --- a --set flag overrides both, and its value is typed by the key
run_config "$tmpdir/flag.out" --set background.enabled=true
require_grep '^background\.enabled=true$' "$tmpdir/flag.out"
run_config "$tmpdir/typed.out" \
  --set tools=file,search \
  --set slow.min_ms=250 \
  --set background.provers=eprover=/bin/eprover,z3=/bin/z3
require_grep '^tools=file,search$' "$tmpdir/typed.out"
require_grep '^slow\.min_ms=250$' "$tmpdir/typed.out"
require_grep '^background\.provers=eprover=/bin/eprover,z3=/bin/z3$' "$tmpdir/typed.out"

# --- --set splits list values only at commas outside brackets and quotes
run_config "$tmpdir/bracket-closers.out" --set 'background.closers=simp[a,b],fs[]'
require_grep '^background\.closers=simp\[a,b\],fs\[\]$' "$tmpdir/bracket-closers.out"
run_config "$tmpdir/bracket-project-closers.out" --set 'background.project_closers=simp[a,b],fs[]'
require_grep '^background\.project_closers=simp\[a,b\],fs\[\]$' "$tmpdir/bracket-project-closers.out"
# A comma inside a bracketed path is part of one provers pair.
run_config "$tmpdir/bracket-provers.out" --set 'background.provers=a=/tmp/p[1,2],b=/tmp/p2'
require_grep '^background\.provers=a=/tmp/p\[1,2\],b=/tmp/p2$' "$tmpdir/bracket-provers.out"
# The printed closers value re-parses to exactly two items, so the inner comma
# must stay inside the first item: feeding it to a checked list key reports
# the whole tactic, not a truncated "simp[a".
closers_value=$(sed -n 's/^background\.closers=//p' "$tmpdir/bracket-closers.out")
run_config "$tmpdir/bracket-roundtrip.out" --set "background.closers=$closers_value"
cmp "$tmpdir/bracket-closers.out" "$tmpdir/bracket-roundtrip.out"
expect_config_failure "$tmpdir/bracket-count.out" --set "tools=$closers_value"
require_grep 'tools has unknown entry: simp\[a,b\]' "$tmpdir/err"

# Count probe on the parsed lists themselves.
cat > "$tmpdir/splitter-test.sml" <<'SML'
val root =
  case OS.Process.getEnv "HOLBUILD_ROOT" of
      SOME path => path
    | NONE => raise Fail "HOLBUILD_ROOT not set";
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure C = HolbuildMcpConfig;
fun cfg flags = C.effective {manifest = NONE, local_config = NONE, flags = flags};
fun check label condition =
  if condition then () else raise Fail ("--set list splitting: " ^ label);
val closers = #closers (#background (cfg [("background.closers", "simp[a,b],fs[]")]));
val _ = check "simp[a,b],fs[] is two closers" (closers = ["simp[a,b]", "fs[]"]);
val project = #project_closers
  (#background (cfg [("background.project_closers", "simp[a,b],fs[]")]));
val _ = check "project_closers is two items" (project = ["simp[a,b]", "fs[]"]);
val mixed = #closers
  (#background (cfg [("background.closers", "tac(A,B),tac{C,D},'q,r',\"x,y\",z")]));
val _ = check "commas in parens, braces and quotes stay inside items"
  (mixed = ["tac(A,B)", "tac{C,D}", "'q,r'", "\"x,y\"", "z"]);
SML
(cd "${HOLBUILD_ROOT:?}" && "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/splitter-test.sml") > "$tmpdir/splitter-test.log" 2>&1 || {
  cat "$tmpdir/splitter-test.log" >&2
  exit 1
}

# --- [mcp.background] is the same table as the dotted key
reset_manifest
rm -f "$project/.holconfig.toml"
cat >> "$project/holproject.toml" <<'TOML'

[mcp.background]
enabled = true
TOML
run_config "$tmpdir/subtable.out"
require_grep '^background\.enabled=true$' "$tmpdir/subtable.out"

# --- an unknown --set key, and a wrong --set type, fail naming flag and key
expect_config_failure "$tmpdir/unknown-flag.out" --set no_such_key=1
require_grep 'holbuild mcp: --set: unknown field in \[mcp\]: no_such_key' "$tmpdir/err"
expect_config_failure "$tmpdir/bad-flag-type.out" --set background.enabled=maybe
require_grep 'holbuild mcp: --set \[mcp\]: background\.enabled must be true or false' "$tmpdir/err"

# --- an invalid .holconfig.toml [mcp] names the file and key
reset_manifest
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
max_workers = 0
TOML
expect_config_failure "$tmpdir/bad-local.out"
require_grep '\.holconfig\.toml \[mcp\]: max_workers must be a whole number of at least 1' "$tmpdir/err"

cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
no_such_key = 1
TOML
expect_config_failure "$tmpdir/unknown-local.out"
require_grep '\.holconfig\.toml: unknown field in \[mcp\]: no_such_key' "$tmpdir/err"

# --- a TOML syntax error names the file in every mcp command, for both files
reset_manifest
rm -f "$project/.holconfig.toml"
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
enabled = tru
TOML
for subcommand in 'config' 'run -- /bin/true' 'rpc -- /bin/true'; do
  # shellcheck disable=SC2086
  expect_mcp_failure_status "$tmpdir/syntax-local.out" $subcommand
  require_grep '\.holconfig\.toml' "$tmpdir/err"
  require_grep 'unexpected' "$tmpdir/err"
  require_grep 'expected' "$tmpdir/err"
done
expect_serve_failure_status "$tmpdir/syntax-local-serve.out"
require_grep '\.holconfig\.toml' "$tmpdir/err"
require_grep 'unexpected' "$tmpdir/err"
require_grep 'expected' "$tmpdir/err"

reset_manifest
rm -f "$project/.holconfig.toml"
cat >> "$project/holproject.toml" <<'TOML'

[mcp]
enabled = tru
TOML
for subcommand in 'config' 'run -- /bin/true' 'rpc -- /bin/true'; do
  # shellcheck disable=SC2086
  expect_mcp_failure_status "$tmpdir/syntax-manifest.out" $subcommand
  require_grep 'holproject\.toml' "$tmpdir/err"
  require_grep 'unexpected' "$tmpdir/err"
  require_grep 'expected' "$tmpdir/err"
done
expect_serve_failure_status "$tmpdir/syntax-manifest-serve.out"
require_grep 'holproject\.toml' "$tmpdir/err"
require_grep 'unexpected' "$tmpdir/err"
require_grep 'expected' "$tmpdir/err"
reset_manifest

# --- Review Focus 4: an invalid .holconfig.toml [mcp] stops mcp serve too
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
max_workers = 0
TOML
if (cd "$project" && printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | "$HOLBUILD_BIN" mcp serve) > "$tmpdir/serve-bad.out" 2> "$tmpdir/serve-bad.err"; then
  echo "holbuild mcp serve accepted an invalid .holconfig.toml [mcp]" >&2
  cat "$tmpdir/serve-bad.out" >&2
  exit 1
fi
require_grep '\.holconfig\.toml' "$tmpdir/serve-bad.err"
require_grep 'max_workers' "$tmpdir/serve-bad.err"

# --- enabled = false in .holconfig.toml: initialize still answers, tools/list
#     is empty and says where it was disabled, and no tool runs
reset_manifest
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
enabled = false
TOML
disabled_answers=$tmpdir/disabled.jsonl
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hol_project_status","arguments":{}}}' |
  (cd "$project" && exec "$HOLBUILD_BIN" mcp serve) > "$disabled_answers" 2> "$tmpdir/serve.err"
answer_has 1 "$disabled_answers" '"protocolVersion"'
answer_has 2 "$disabled_answers" '"tools":\[\]'
answer_has 2 "$disabled_answers" '"note":"disabled by \.holconfig\.toml"'
answer_has 3 "$disabled_answers" '"isError":true'
answer_has 3 "$disabled_answers" 'disabled by \.holconfig\.toml'

# --- --set is accepted by mcp serve and leaves the server enabled
reset_manifest
rm -f "$project/.holconfig.toml"
enabled_answers=$tmpdir/enabled.jsonl
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' |
  (cd "$project" && exec "$HOLBUILD_BIN" mcp serve --set background.enabled=true) > "$enabled_answers" 2> "$tmpdir/serve.err"
answer_has 1 "$enabled_answers" '"protocolVersion"'
answer_has 2 "$enabled_answers" '"name":"hol_project_status"'

# --- the skill: printed as shipped and installed into a directory
skill_text=$tmpdir/SKILL.printed
(cd "$project" && "$HOLBUILD_BIN" mcp skill) > "$skill_text" 2> "$tmpdir/skill.err" || {
  echo "holbuild mcp skill failed" >&2
  cat "$tmpdir/skill.err" >&2
  exit 1
}
test "$(head -n 1 "$skill_text")" = "---" || { echo "the skill does not start with front matter" >&2; head -n 5 "$skill_text" >&2; exit 1; }
require_grep 'hol_check' "$skill_text"
test "$(cd "$project" && "$HOLBUILD_BIN" mcp skill | head -1)" = "---" || { echo "holbuild mcp skill | head -1 is not ---" >&2; exit 1; }
install_dir=$tmpdir/skill-install/nested
(cd "$project" && "$HOLBUILD_BIN" mcp skill install "$install_dir") > "$tmpdir/install.out" 2> "$tmpdir/install.err" || {
  echo "holbuild mcp skill install failed" >&2
  cat "$tmpdir/install.err" >&2
  exit 1
}
test -f "$install_dir/SKILL.md" || { echo "mcp skill install did not create SKILL.md in $install_dir" >&2; exit 1; }
cmp -s "$skill_text" "$install_dir/SKILL.md" || { echo "the installed skill differs from the printed text" >&2; exit 1; }

# --- the plan fingerprint is the same with and without [mcp] tables in both files
reset_manifest
rm -f "$project/.holconfig.toml"
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;

val _ = new_theory "A";

val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);

val _ = export_theory();
SML
plan_names() {
  rm -rf "$project/.holbuild/plan"
  (cd "$project" && "$HOLBUILD_BIN" build > "$tmpdir/build.out" 2>&1) || {
    cat "$tmpdir/build.out" >&2
    exit 1
  }
  ls "$project/.holbuild/plan" | sort > "$1"
  test -s "$1" || { echo "no plan record was written" >&2; exit 1; }
}
plan_names "$tmpdir/plan-plain"
cat >> "$project/holproject.toml" <<'TOML'

[mcp]
enabled = true
max_workers = 1
TOML
cat > "$project/.holconfig.toml" <<'TOML'
[mcp]
enabled = false
background.enabled = true
TOML
plan_names "$tmpdir/plan-mcp"
if ! cmp -s "$tmpdir/plan-plain" "$tmpdir/plan-mcp"; then
  echo "an [mcp] table in the manifest or .holconfig.toml changed the plan fingerprint" >&2
  diff "$tmpdir/plan-plain" "$tmpdir/plan-mcp" >&2 || true
  exit 1
fi

echo "mcp-config: ok"
