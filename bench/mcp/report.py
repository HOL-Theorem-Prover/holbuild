"""The table of the MCP benchmark (README.md).

    python3 -I bench/mcp/report.py [RUNS_DIR]

Reads every run under RUNS_DIR (default: runs/ next to this file) and prints
one row per run and one summary row per arm. Nothing here calls a model.

A theorem counts as proved when the judge found it in the built theory with
the reference's statement (expected.tsv) and no oracle tag but DISK_THM.
Tokens and cost are what Claude Code reports in its final `result` event;
turns and tool calls are counted from the stream itself.
"""

import json
import pathlib
import statistics
import sys

here = pathlib.Path(__file__).resolve().parent
runs_dir = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else here / "runs"
# expected.tsv of the task: next to the runs directory, else the default task
task = runs_dir.resolve().parent if (runs_dir.resolve().parent / "expected.tsv").exists() else here

expected = {}
for line in (task / "expected.tsv").read_text().splitlines():
    name, statement = line.split("\t", 1)
    expected[name] = statement


def read_env(path):
    values = {}
    for line in path.read_text().splitlines():
        key, _, value = line.partition("=")
        values[key] = value
    return values


def judge(run):
    """(proved names, theorems whose statement is not the reference's)."""
    theorems = (run / "theorems.txt").read_text().split()
    found = {}
    for line in (run / "judge.tsv").read_text().splitlines():
        _, name, tags, statement = line.split("\t", 3)
        found[name] = (tags, statement)
    proved, changed = [], []
    for name in theorems:
        if name not in found:
            continue
        tags, statement = found[name]
        if statement != expected[name]:
            changed.append(name)
        elif tags in ("", "DISK_THM"):
            proved.append(name)
    # a definition the agent changed changes what every theorem says
    for name in expected:
        if name not in theorems and name in found and found[name][1] != expected[name]:
            changed.append(name)
    return proved, changed, len(theorems)


def stream(run):
    """Counts from Claude Code's stream-json output."""
    turns = 0
    tools = {}
    result = None
    for line in (run / "stream.jsonl").read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind = event.get("type")
        if kind == "assistant":
            turns += 1
            for block in event.get("message", {}).get("content", []):
                if block.get("type") == "tool_use":
                    name = block.get("name", "?")
                    tools[name] = tools.get(name, 0) + 1
        elif kind == "result":
            result = event
    usage = (result or {}).get("usage", {})
    text = (run / "stream.jsonl").read_text()
    return {
        # the agent was told to stay in its directory; the reference proofs
        # are in this one
        "saw_reference": str(task) in text or str(here) in text or "bench/mcp" in text,
        "has_result": result is not None,
        "turns": turns,
        "reported_turns": (result or {}).get("num_turns"),
        "tools": tools,
        "calls": sum(tools.values()),
        "mcp_calls": sum(n for name, n in tools.items() if name.startswith("mcp__")),
        "input": usage.get("input_tokens", 0),
        "cache_write": usage.get("cache_creation_input_tokens", 0),
        "cache_read": usage.get("cache_read_input_tokens", 0),
        "output": usage.get("output_tokens", 0),
        "cost": (result or {}).get("total_cost_usd"),
        "api_ms": (result or {}).get("duration_api_ms"),
        "is_error": (result or {}).get("is_error"),
    }


rows = []
for run in sorted(p for p in runs_dir.iterdir() if (p / "run.env").exists()):
    env = read_env(run / "run.env")
    proved, changed, total = judge(run)
    counts = stream(run)
    if env.get("forbidden") and env["forbidden"] in (run / "stream.jsonl").read_text():
        counts["saw_reference"] = True
    rows.append({"run": run.name, "arm": env["arm"], "env": env, "proved": proved,
                 "changed": changed, "total": total, **counts})

if not rows:
    raise SystemExit(f"no runs under {runs_dir}")


def all_in(row):
    return row["input"] + row["cache_write"] + row["cache_read"]


def money(value):
    return "-" if value is None else f"{value:.2f}"


print("| run | proved | wall s | turns | tool calls | of them MCP | input tok (new + cached) | output tok | cost $ | notes |")
print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
for row in rows:
    notes = []
    if row["env"]["build_status"] != "0":
        notes.append("final build failed")
    if row["env"]["agent_status"] != "0":
        notes.append(f"agent exit {row['env']['agent_status']}")
    if row["changed"]:
        notes.append("statement changed: " + " ".join(row["changed"]))
    if row["env"].get("leftover_processes", "0") != "0":
        notes.append(f"{row['env']['leftover_processes']} process(es) left")
    if row["env"].get("slept", "0") != "0":
        notes.append(f"VOID: the machine slept {row['env']['slept']} time(s) during the run")
    if row["saw_reference"]:
        notes.append("INVALID: the run touched a path that holds the reference proofs")
    if row["arm"] in ("plain", "mcp") and not row["has_result"]:
        notes.append("no result event: tokens unknown")
    print(f"| {row['run']} | {len(row['proved'])}/{row['total']} | "
          f"{int(row['env']['wall_ms']) / 1000:.0f} | {row['turns']} | {row['calls']} | "
          f"{row['mcp_calls']} | {row['input'] + row['cache_write']} + {row['cache_read']} | "
          f"{row['output']} | {money(row['cost'])} | {'; '.join(notes)} |")

print()
print("| arm | runs | proved (each) | wall s median | turns median | tool calls median | "
      "input tok median | output tok median | cost $ median |")
print("| --- | --- | --- | --- | --- | --- | --- | --- | --- |")
for arm in sorted({row["arm"] for row in rows}):
    mine = [row for row in rows if row["arm"] == arm]
    costs = [row["cost"] for row in mine if row["cost"] is not None]
    print(f"| {arm} | {len(mine)} | {' '.join(str(len(r['proved'])) for r in mine)} | "
          f"{statistics.median(int(r['env']['wall_ms']) for r in mine) / 1000:.0f} | "
          f"{statistics.median(r['turns'] for r in mine):.0f} | "
          f"{statistics.median(r['calls'] for r in mine):.0f} | "
          f"{statistics.median(all_in(r) for r in mine):.0f} | "
          f"{statistics.median(r['output'] for r in mine):.0f} | "
          f"{money(statistics.median(costs)) if costs else '-'} |")

print()
print("Tool calls by tool:")
for row in rows:
    if row["tools"]:
        print(f"  {row['run']}: " + ", ".join(f"{name} {n}" for name, n in sorted(row["tools"].items())))

print()
print("Proved, per theorem (runs that proved it / runs of the arm):")
theorems = [line for line in (runs_dir / rows[0]["run"] / "theorems.txt").read_text().split()]
arms = sorted({row["arm"] for row in rows})
print("| theorem | " + " | ".join(arms) + " |")
print("| --- |" + " --- |" * len(arms))
for name in theorems:
    cells = []
    for arm in arms:
        mine = [row for row in rows if row["arm"] == arm]
        cells.append(f"{sum(name in r['proved'] for r in mine)}/{len(mine)}")
    print(f"| {name} | " + " | ".join(cells) + " |")
