# Does the MCP server help an agent fill proof gaps?

A small experiment to decide whether `holbuild mcp serve` is worth building
further. An agent gets a HOL4 script with nine theorems whose proofs are
`cheat` and is asked to prove them, once with Claude Code as it is (file
tools and a shell, checking with `holbuild build`) and once with the MCP
server's `hol_*` tools added. We compare wall-clock time and tokens, with the
number of theorems proved as the sanity check.

## What is here

| file | what it is |
| --- | --- |
| `reference/` | the project with real proofs: every gap is known to be provable |
| `expected.tsv` | each theorem's statement as the reference builds it, with types |
| `prompt.md`, `prompt-mcp.md` | the prompt; the second is the one paragraph only the `mcp` arm gets |
| `run.sh ARM N` | one run: fresh copy, agent, judge. Logs in `runs/ARM-N/` |
| `judge.sml` | prints each theorem of the built theory with its oracle tags |
| `report.py` | the table over all runs |
| `check.sh` | checks the harness itself; calls no model |

The gaps (`reference/src/GapsScript.sml`) are consequences of HOL's list, set
and finite-map libraries, none a library theorem as it stands, so a proof
cannot be a name recalled from memory: two easy (one `simp`), five medium
(two or three lemmas, or an induction), two hard (an association-list lemma
that has to be found; an induction that needs a stronger statement).

## Running it

Everything runs inside an environment where holbuild works (Poly/ML on
`PATH`), for example `nix develop <a project's flake> -c ...`.

    make                                  # bin/holbuild
    bench/mcp/check.sh                    # the harness, no model, free
    bench/mcp/run.sh plain 1              # one paid run without MCP
    bench/mcp/run.sh mcp 1                # one paid run with MCP
    python3 -I bench/mcp/report.py        # the table

Three runs per arm, alternating arms (`plain 1`, `mcp 1`, `plain 2`, ...) so
that a slow hour hits both. `BENCH_MODEL` (default `claude-opus-5-5`; the model that answered is in the stream),
`BENCH_BUDGET_USD` (default 5 per run) and `BENCH_TIMEOUT_S` (default 1800)
override the defaults.

## What makes the comparison fair

- **Same everything but the tools.** Both arms get the same model, flags,
  budget, time limit and prompt; the `mcp` arm gets the server and one
  paragraph saying it is there. The `mcp` arm may still use the shell and the
  build: the question is what the tools add, not what replaces what.
- **A fresh copy outside this repository** for every run, with no `.git`, so
  neither history nor `reference/` is beside the agent. It is on the same
  machine, though, and the prompt only asks the agent to stay in its
  directory; `report.py` marks a run INVALID if its log mentions `bench/mcp`.
- **Both arms start from a built project**, so neither pays the first build.
- **No user settings, no other MCP server, no web** (`--setting-sources
  project --strict-mcp-config --disallowedTools WebSearch WebFetch`).

## What counts as proved

After the agent stops, `run.sh` builds what it left and `judge.sml` reads the
theorems back from the built theory. A theorem is proved when its statement,
printed with types, equals `expected.tsv` and its only oracle tag is
`DISK_THM` (a `cheat` leaves the tag `cheat`). A statement or definition the
agent changed is reported and not counted. A build that fails counts as
nothing proved. The agent's own claim is never used.

## What is measured

| column | from |
| --- | --- |
| proved | the judge |
| wall s | `run.sh`, around the agent only (not the first build or the judge) |
| turns | assistant messages in Claude Code's stream |
| tool calls, of them MCP | `tool_use` blocks in the stream, by tool name |
| input tokens (new + cached), output tokens, cost | the `usage` and `total_cost_usd` of the stream's final `result` event |

## Limits

- Three runs per arm show a large difference, not a small one: agent runs
  vary a lot, so read the per-run rows, not only the medians.
- One script, nine gaps, one model: a go/no-go signal, not a general result.
- Library-style lemmas are what a model knows best. The tools' retrieval may
  matter more on a project's own theorems, which this does not measure.
- Not yet run with a model: the flags are taken from `claude --help` and the
  stream fields from a hand-written fixture (`check.sh`). The first paid run
  is the test of both; check its row before running the rest.

## Regenerating `expected.tsv`

After changing `reference/src/GapsScript.sml`:

    bench/mcp/run.sh dry-full 0 && cut -f2,4 bench/mcp/runs/dry-full-0/judge.tsv > bench/mcp/expected.tsv
