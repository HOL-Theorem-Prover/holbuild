import json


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
