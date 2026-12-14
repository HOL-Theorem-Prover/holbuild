#!/usr/bin/env bash
# Checks of the benchmark's own harness. Calls no model and costs nothing.
#
#   nix develop <project> -c bench/mcp/check.sh
#
# 1. the reference proofs judge as 9/9, the untouched project as 0/9;
# 2. a run that changed a statement, or left a cheat, is not counted;
# 3. report.py counts turns, tool calls and tokens from a recorded stream.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/holbuild-bench-check.XXXXXX")
trap 'rm -rf "$tmp" "$here/runs/dry-full-check" "$here/runs/dry-none-check"' EXIT
fail() { echo "check: $1" >&2; exit 1; }

"$here/run.sh" dry-full check > /dev/null
"$here/run.sh" dry-none check > /dev/null
mkdir "$tmp/runs"
cp -R "$here/runs/dry-full-check" "$tmp/runs/full"
cp -R "$here/runs/dry-none-check" "$tmp/runs/none"

# the reference's statements are the ones recorded
cut -f2,4 "$tmp/runs/full/judge.tsv" | cmp -s - "$here/expected.tsv" ||
  fail "expected.tsv is not what the reference builds to: regenerate it (README)"

# a run whose agent weakened one statement and proved that instead
cp -R "$tmp/runs/full" "$tmp/runs/tampered"
awk -F'\t' 'BEGIN { OFS = "\t" } $2 == "fdom_tally" { $4 = "T" } { print }' \
  "$tmp/runs/full/judge.tsv" > "$tmp/runs/tampered/judge.tsv"

# a recorded stream: two assistant turns, three tool calls (one MCP), a result
cp -R "$tmp/runs/full" "$tmp/runs/stream"
sed -i.bak 's/^arm=.*/arm=mcp/' "$tmp/runs/stream/run.env"
cat > "$tmp/runs/stream/stream.jsonl" <<'JSON'
{"type":"system","subtype":"init","tools":["Bash","mcp__holbuild__hol_search"]}
{"type":"assistant","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","name":"Bash","input":{}},{"type":"tool_use","name":"mcp__holbuild__hol_search","input":{}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","content":"y"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{}}]}}
{"type":"result","subtype":"success","is_error":false,"num_turns":2,"duration_api_ms":1234,"total_cost_usd":0.5,"usage":{"input_tokens":100,"cache_creation_input_tokens":20,"cache_read_input_tokens":3000,"output_tokens":40}}
JSON

report=$(python3 -I "$here/report.py" "$tmp/runs")
row() { printf '%s\n' "$report" | grep -F "| $1 |" | head -n 1; }
row full | grep -qF '| 9/9 |' || fail "the reference proofs were not judged 9/9: $(row full)"
row none | grep -qF '| 0/9 |' || fail "the untouched project was not judged 0/9: $(row none)"
row tampered | grep -qF '| 8/9 |' || fail "a changed statement was counted: $(row tampered)"
row tampered | grep -qF 'statement changed: fdom_tally' || fail "a changed statement was not reported"
row stream | grep -qF '| 2 | 3 | 1 | 120 + 3000 | 40 | 0.50 |' || fail "the stream was miscounted: $(row stream)"

echo "bench/mcp check: ok"
