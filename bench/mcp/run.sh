#!/usr/bin/env bash
# One run of the MCP benchmark (README.md).
#
#   bench/mcp/run.sh ARM N
#
# ARM is `plain` (Claude Code with its file tools and a shell), `mcp` (the
# same, plus `holbuild mcp serve`), or one of the two checks of the harness
# itself, which call no model: `dry-full` (the reference proofs: all proved)
# and `dry-none` (nothing done: none proved). N names the run.
#
# Run it inside the environment holbuild needs (Poly/ML on PATH), e.g.
#   nix develop <project> -c bench/mcp/run.sh mcp 1
#
# The agent works in a fresh copy of the project outside this repository, so
# neither git history nor the reference is next to it. Logs go to
# bench/mcp/runs/ARM-N/.
set -euo pipefail

arm=${1:?arm: plain | mcp | dry-full | dry-none}
n=${2:?run number}
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# The task: a directory with reference/ (the project with real proofs),
# task.env (script_rel=, theory=, forbidden= a path fragment the agent must not touch), prompt.md, expected.tsv and optionally gaps.txt
# (the theorems to cheat; default: every theorem of the script).
task=$(cd "${BENCH_TASK:-$here}" && pwd)
script_rel=src/GapsScript.sml
theory=Gaps
forbidden=
if [ -r "$task/task.env" ]; then . "$task/task.env"; fi
holbuild=${HOLBUILD_BIN:-$(cd "$here/../.." && pwd)/bin/holbuild}
model=${BENCH_MODEL:-claude-opus-5-5}
budget_usd=${BENCH_BUDGET_USD:-5}
timeout_s=${BENCH_TIMEOUT_S:-1800}
out=$task/runs/$arm-$n
unset HOLDIR

test -x "$holbuild" || { echo "no holbuild at $holbuild (run make)" >&2; exit 2; }
test ! -e "$out" || { echo "$out exists: pick another run number" >&2; exit 2; }
mkdir -p "$out"

work=$(mktemp -d "${TMPDIR:-/tmp}/holbuild-bench.XXXXXX")
project=$work/project
tools=$work/bin
mkdir -p "$project" "$tools"
ln -s "$holbuild" "$tools/holbuild"
export PATH=$tools:$PATH

# --- the project the agent gets: the reference with every proof body a cheat
cp "$task/reference/holproject.toml" "$project/"
cp -R "$task/reference/src" "$project/src"
script=$project/$script_rel
if [ -r "$task/gaps.txt" ]; then
  cp "$task/gaps.txt" "$out/theorems.txt"
else
  "$holbuild" mcp outline "$script" | awk -F'\t' '$1 == "Theorem" { print $2 }' > "$out/theorems.txt"
fi
if [ "$arm" != dry-full ]; then
  while read -r theorem; do
    printf '  cheat\n' | "$holbuild" mcp replace "$script" "$theorem" > "$script.new"
    mv "$script.new" "$script"
  done < "$out/theorems.txt"
fi
cp "$script" "$out/script.before.sml"

# Both arms start from a built project: the libraries are loaded from the
# cache and the theory exists, so neither pays the first build.
(cd "$project" && holbuild build -j2 > "$out/prebuild.log" 2>&1) || {
  echo "the project did not build before the run: $out/prebuild.log" >&2; exit 1; }

# --- the agent
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
started=$(now_ms)
agent_status=0
case "$arm" in
  plain|mcp)
    prompt=$(cat "$task/prompt.md")
    if [ "$arm" = mcp ]; then
      prompt="$prompt$(cat "$here/prompt-mcp.md")"
      printf '{"mcpServers":{"holbuild":{"command":"%s","args":["mcp","serve"]}}}\n' "$holbuild" > "$work/mcp.json"
    else
      printf '{"mcpServers":{}}\n' > "$work/mcp.json"
    fi
    printf '%s\n' "$prompt" > "$out/prompt.txt"
    # The same flags for both arms; only the MCP configuration and one
    # paragraph of the prompt differ. No user or project settings, no MCP
    # server but ours, no web.
    (cd "$project" && perl -e 'alarm shift; exec @ARGV' "$timeout_s" \
       claude -p "$prompt" \
         --model "$model" \
         --output-format stream-json --verbose \
         --permission-mode bypassPermissions \
         --strict-mcp-config --mcp-config "$work/mcp.json" \
         --setting-sources project \
         --disallowedTools WebSearch WebFetch \
         --max-budget-usd "$budget_usd" \
         < /dev/null > "$out/stream.jsonl" 2> "$out/agent.err") || agent_status=$?
    ;;
  dry-full|dry-none)
    : > "$out/stream.jsonl"
    ;;
  *) echo "unknown arm $arm" >&2; exit 2 ;;
esac
finished=$(now_ms)

# Did the machine sleep during the agent's run? Then its wall time is void.
slept=0
if command -v pmset > /dev/null 2>&1; then
  slept=$(pmset -g log 2> /dev/null | perl -e '
    use Time::Local; my ($from, $to) = map { $_ / 1000 } @ARGV; my $n = 0;
    while (<STDIN>) {
      next unless /^(\d+)-(\d+)-(\d+) (\d+):(\d+):(\d+) \S+ Sleep\s/;
      my $t = timelocal($6, $5, $4, $3, $2 - 1, $1);
      $n++ if $t >= $from && $t <= $to;
    }
    print $n;' "$started" "$finished")
fi

# --- the judge: a build of what the agent left, then the theorems' tags
cp "$script" "$out/script.after.sml"
build_status=0
(cd "$project" && holbuild build -j2 > "$out/build.log" 2>&1) || build_status=$?
if [ "$build_status" = 0 ]; then
  (cd "$project" && BENCH_THEORY=$theory holbuild run "$here/judge.sml" < /dev/null 2> "$out/judge.err" | grep '^JUDGE' > "$out/judge.tsv") || true
else
  : > "$out/judge.tsv"
fi

# Processes of this run still alive two seconds after the judge: HOL (poly)
# or holbuild itself. holbuild's own watcher shells take a moment to go.
sleep 2
ps -axo pid=,comm=,args= | grep -F "$work" |
  awk '{ n = split($2, p, "/"); if (p[n] == "poly" || p[n] == "holbuild") print }' > "$out/leftover.txt" || true
leftover=$(wc -l < "$out/leftover.txt" | tr -d " ")

cat > "$out/run.env" <<META
arm=$arm
run=$n
model=$model
wall_ms=$((finished - started))
agent_status=$agent_status
build_status=$build_status
leftover_processes=$leftover
slept=$slept
forbidden=$forbidden
workdir=$work
holbuild=$("$holbuild" --version | head -n 1) $(git -C "$here" rev-parse --short HEAD 2>/dev/null || echo unknown)
claude=$(claude --version 2>/dev/null | head -n 1 || echo none)
META
rm -rf "$work"
echo "$arm-$n: agent=$agent_status build=$build_status wall_ms=$((finished - started)) -> $out"
