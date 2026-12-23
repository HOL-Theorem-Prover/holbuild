from contextlib import contextmanager
import json
from pathlib import Path
import subprocess


def decode_plan(plan):
    """Expand a v3 plan for assertions over source records and descriptors."""
    assert plan["api_version"] == 3 and plan["type"] == "plan"
    strings = plan.pop("strings")
    lists = [[strings[index] for index in row] for row in plan.pop("lists")]

    def expand(row, fields):
        for field in fields:
            row[field] = strings[row[field]]

    def expand_lists(row, fields):
        for field in fields:
            row[field] = lists[row[field]]

    def file(row):
        expand(row, ("path", "sha256"))

    def facts(row):
        file(row["file"])
        row["dependencies"] = [lists[index] for index in row["dependencies"]]

    def descriptor(rows):
        lines = []
        for tag, *fields in rows:
            name = strings[tag]
            if name == "L":
                values = ["\x02".join(lists[index]) for index in fields]
            else:
                values = [strings[index] for index in fields]
            lines.append("\x01".join([name, *values]) + "\n")
        return "".join(lines)

    for node in plan["nodes"]:
        expand(node, ("key", "id", "stem", "input_key", "self_key", "deps_key", "run_contract"))
        expand_lists(node, ("libraries", "preload_order_lines"))
        expand_lists(node["reuse"], ("extra_outputs",))
        if node["descriptor"] is not None:
            node["descriptor"] = descriptor(node["descriptor"])
    for record in plan["records"]:
        expand(record, ("key", "kind", "input_key", "self_input_key"))
        expand_lists(record, ("edges", "input_lines"))
        if record["facts"] is not None:
            facts(record["facts"])
        for entry in record["extra_inputs"]:
            file(entry)
        action = record["action"]
        expand_lists(action, ("head", "before_inputs", "after_inputs"))
        action["deps"] = [strings[dep] if isinstance(dep, int) else [strings[index] for index in dep]
                          for dep in action["deps"]]
    for entry in plan["entry_sources"]:
        facts(entry)
    for guard in plan["guards"]:
        expand(guard, ("path", "reason"))
    for field in ("roots", "split_libraries"):
        plan[field] = [strings[index] for index in plan[field]]
    index = plan["load_index"]
    if index is not None:
        expand(index, ("key",))
        for field in ("modules", "owners"):
            index[field] = [[strings[name], strings[row]] for name, row in index[field]]
    for generator in plan.get("generators", []):
        expand(generator, ("theory",))
        for output in generator["outputs"]:
            expand(output, ("declaration", "path"))
        generator["waits"] = [strings[name] for name in generator["waits"]]
    return plan


def load_plan(data: str | bytes | bytearray):
    return decode_plan(json.loads(data))


def run_cli(args, cwd, *, expected=0, env=None, input_text=None):
    run = subprocess.run(
        args, cwd=cwd, capture_output=True, text=True, timeout=120, env=env, input=input_text,
    )
    assert run.returncode == expected, (args, run.returncode, run.stdout, run.stderr)
    return run.stdout


@contextmanager
def staged(project: Path, root: Path, paths):
    """ROOT holding the project's files at PATHS that exist there, removed afterwards."""
    copies = []
    for path in map(Path, paths):
        source = project / path
        if not path.is_absolute() and (source.is_symlink() or source.is_file()):
            dest = root / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            if source.is_symlink():
                dest.symlink_to(source.resolve())
            else:
                dest.write_bytes(source.read_bytes())
            copies.append(dest)
    try:
        yield root
    finally:
        for path in copies:
            path.unlink()


def slice_for(base, changes, sources=()):
    """The part of a base plan that `--base-slice` reads for these changes."""
    changed = {change["path"] for change in changes}
    records = {record["key"]: record for record in base["records"]}
    if base.get("unplanned_edits"):
        planned = {row["file"]["path"] for row in
                   [record["facts"] for record in base["records"] if record["facts"]] + base["entry_sources"]}
        changes = [dict(change, planned=False) if change["kind"] == "modified" and change["path"] not in planned
                   else change for change in changes]
    dirty = set()
    deps_dirty = set()
    for key, record in records.items():
        if any(parent in dirty for parent in record["edges"]):
            deps_dirty.add(key)
            dirty.add(key)
        if record["facts"] and record["facts"]["file"]["path"] in changed:
            dirty.add(key)

    nodes = [node for node in base["nodes"] if node["key"] in dirty]
    boundary = {}
    libraries = set()
    visited = set()
    def add_ancestors(key):
        if key in visited:
            return
        visited.add(key)
        record = records[key]
        if key not in dirty:
            boundary[key] = {name: record[name] for name in ("key", "input_key", "edges")}
        for parent in record["edges"]:
            add_ancestors(parent)

    for key in dirty:
        for parent in records[key]["edges"]:
            if parent not in dirty:
                boundary[parent] = {name: records[parent][name] for name in ("key", "input_key")}
    for node in nodes:
        libraries.update(node["libraries"])
        if node["key"] in deps_dirty:
            for parent in records[node["key"]]["edges"]:
                add_ancestors(parent)

    dirty_rows = [record for key, record in records.items() if key in dirty]
    boundary_rows = list(boundary.values())
    source_index = {row["key"]: index for index, row in enumerate(boundary_rows + dirty_rows)}
    for row in boundary_rows:
        if "edges" in row:
            row["edges"] = [source_index[key] for key in row["edges"]]

    return dict(
        api_version=base["api_version"], minimum_version=base["minimum_version"], request=base["request"],
        toolchain=base["toolchain"], changes=changes, nodes=nodes,
        load_index_key=base["load_index_key"], plan_deps_key=base["plan_deps_key"],
        pipeline_switch=base["pipeline_switch"],
        slice_compatible=base["slice_compatible"],
        config_environment=base["config_environment"],
        records=dirty_rows,
        boundary=boundary_rows,
        libraries=[{name: records[key][name] for name in ("key", "self_input_key")} for key in libraries - dirty],
        guards=[guard for guard in base["guards"]
                if guard["path"] in changed or guard["reason"] == "source_alias_changed"],
        entry_sources=[row for row in base["entry_sources"] if row["file"]["path"] in changed],
        split_libraries=base["split_libraries"], sources=list(sources),
        **{name: base[name] for name in ("roots", "generators") if name in base},
    )


def patched(base, delta):
    """The plan a delta makes of its base: rows by key, in the order the roots reach them."""
    records = {row["key"]: row for row in base["records"] + delta["records"]}
    nodes = {row["key"]: row for row in base["nodes"] + delta["nodes"]}
    order = {}
    stack = [(key, False) for key in reversed(base["roots"])]
    while stack:
        key, done = stack.pop()
        if done:
            order[key] = None
        elif key not in order:
            stack.append((key, True))
            stack.extend((parent, False) for parent in reversed(records[key]["edges"]))
    ordinals = {key: index for index, key in enumerate(key for key in order if key in nodes)}
    parents = {}
    for key in order:
        parents[key] = sorted({ordinal for edge in records[key]["edges"]
                               for ordinal in ([ordinals[edge]] if edge in nodes else parents[edge])})
    for node in delta["nodes"]:
        assert node["edges"] == parents[node["key"]], node["key"]
    return dict(base, records=[records[key] for key in order],
                nodes=[dict(nodes[key], edges=parents[key]) for key in order if key in nodes])


def table_rows(table: str, overlay: str = ""):
    """The rows of a dependency table by key, with an overlay's rows in place."""
    checkouts, rows = [], {}
    lines = iter(table.split("\n")[1:-1])
    for line in lines:
        if line.startswith("N"):
            fields = line.split("\x01")
            rows[fields[1]] = [fields, next(lines)]
        else:
            checkouts.append(line)
    updates = iter(overlay.split("\n")[2:-1])
    for line in updates:
        kind, *fields = line.split("\x01")
        if kind == "D":
            old = rows[fields[0]][0]
            old[2:4] = fields[1:3]
            if fields[3]:
                old[4] = fields[3]
            if fields[4] == "true":
                old[5:7] = fields[4:6]
        elif kind == "R":
            fields = next(updates).split("\x01")
            rows[fields[1]] = [fields, next(updates)]
        else:
            assert kind == "X", line
            rows.pop(fields[0], None)
    return checkouts, rows
