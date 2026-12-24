#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
mkdir -p "$project/data" "$project/scripts" "$project/src"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "generated_source"

[build]
members = ["src", "gen"]

[[generate]]
name = "copy-spec"
command = ["python3", "scripts/copy_spec.py", "data/spec.txt", "gen/spec.txt", "data/copy.count"]
inputs = ["scripts/copy_spec.py", "data/spec.txt"]
outputs = ["gen/spec.txt"]

[[generate]]
name = "make-theory"
deps = ["copy-spec"]
command = ["python3", "scripts/gen_theory.py", "gen/spec.txt", "gen/GScript.sml", "data/theory.count"]
inputs = ["scripts/gen_theory.py", "gen/spec.txt"]
outputs = ["gen/GScript.sml"]

[[generate]]
name = "unused-theory"
command = ["tool-that-must-not-be-installed", "gen/UnusedScript.sml"]
outputs = ["gen/UnusedScript.sml"]
TOML
cat > "$project/scripts/copy_spec.py" <<'PY'
from pathlib import Path
import sys
src = Path(sys.argv[1])
out = Path(sys.argv[2])
count = Path(sys.argv[3])
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(src.read_text())
count.write_text(count.read_text() + "x" if count.exists() else "x")
oom_score = Path("/proc/self/oom_score_adj")
if oom_score.is_file():
    count.with_suffix(".oom-score").write_text(oom_score.read_text())
PY
cat > "$project/scripts/gen_theory.py" <<'PY'
from pathlib import Path
import sys
spec = Path(sys.argv[1]).read_text().strip()
out = Path(sys.argv[2])
count = Path(sys.argv[3])
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(f'''open HolKernel Parse boolLib bossLib;
val _ = new_theory "G";

(* generated spec: {spec} *)
Theorem generated_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED

val _ = export_theory();
''')
count.write_text(count.read_text() + "x" if count.exists() else "x")
PY
printf 'first\n' > "$project/data/spec.txt"
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Theorem ordinary: T
Proof ACCEPT_TAC TRUTH
QED
SML

(cd "$project" && "$HOLBUILD_BIN" context) > "$tmpdir/context.log"
[[ ! -e "$project/gen/spec.txt" && ! -e "$project/gen/GScript.sml" ]] || {
  echo "metadata-only context unexpectedly prepared generators" >&2
  exit 1
}
[[ ! -e "$project/data/copy.count" && ! -e "$project/data/theory.count" ]] || {
  echo "package graph resolution unexpectedly ran generators" >&2
  exit 1
}

ordinary_log=$tmpdir/ordinary.log
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$ordinary_log"
require_file "$project/.holbuild/obj/src/ATheory.dat"
[[ ! -e "$project/gen/spec.txt" && ! -e "$project/gen/GScript.sml" &&
   ! -e "$project/gen/UnusedScript.sml" ]] || {
  echo "building an ordinary theory ran an unreachable generator" >&2
  exit 1
}

first_log=$tmpdir/first.log
(cd "$project" && "$HOLBUILD_BIN" build GTheory) > "$first_log"
require_file "$project/gen/spec.txt"
require_file "$project/gen/GScript.sml"
require_file "$project/.holbuild/obj/gen/GTheory.dat"
require_grep "generated spec: first" "$project/gen/GScript.sml"
[[ "$(wc -c < "$project/data/copy.count" | tr -d ' ')" = "1" ]] || { echo "copy generator did not run once" >&2; exit 1; }
[[ "$(wc -c < "$project/data/theory.count" | tr -d ' ')" = "1" ]] || { echo "theory generator did not run once" >&2; exit 1; }
if [[ -r /proc/self/oom_score_adj ]]; then
  cmp /proc/self/oom_score_adj "$project/data/copy.oom-score"
fi

second_log=$tmpdir/second.log
(cd "$project" && "$HOLBUILD_BIN" --verbose build GTheory) > "$second_log"
require_grep "GTheory is up to date" "$second_log"
[[ "$(wc -c < "$project/data/copy.count" | tr -d ' ')" = "1" ]] || { echo "copy generator reran despite unchanged inputs" >&2; exit 1; }
[[ "$(wc -c < "$project/data/theory.count" | tr -d ' ')" = "1" ]] || { echo "theory generator reran despite unchanged inputs" >&2; exit 1; }

printf 'second\n' > "$project/data/spec.txt"
third_log=$tmpdir/third.log
(cd "$project" && "$HOLBUILD_BIN" build GTheory) > "$third_log"
require_grep "generated spec: second" "$project/gen/GScript.sml"
[[ "$(wc -c < "$project/data/copy.count" | tr -d ' ')" = "2" ]] || { echo "copy generator did not rerun after input changed" >&2; exit 1; }
[[ "$(wc -c < "$project/data/theory.count" | tr -d ' ')" = "2" ]] || { echo "theory generator did not rerun after generated input changed" >&2; exit 1; }

printf 'poisoned generated source\n' > "$project/gen/GScript.sml"
repair_log=$tmpdir/repair.log
(cd "$project" && "$HOLBUILD_BIN" build GTheory) > "$repair_log"
require_grep "generated spec: second" "$project/gen/GScript.sml"
if grep -q "poisoned" "$project/gen/GScript.sml"; then
  echo "declared generated output was not overwritten/repaired" >&2
  exit 1
fi
[[ "$(wc -c < "$project/data/copy.count" | tr -d ' ')" = "2" ]] || { echo "unaffected dependency generator reran during repair" >&2; exit 1; }
[[ "$(wc -c < "$project/data/theory.count" | tr -d ' ')" = "3" ]] || { echo "theory generator did not rerun to repair changed output" >&2; exit 1; }

# A consumer of an ordinary theory from a dependency must not need tools used
# only by an unrelated generator in that dependency.
dep_project=$tmpdir/generator-dependency
consumer_project=$tmpdir/generator-consumer
mkdir -p "$dep_project/src" "$dep_project/shim/src"
cat > "$dep_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "generator-dependency"

[build]
members = ["src", "gen"]

[[generate]]
name = "unused-dependency-theory"
command = ["dependency-tool-that-must-not-be-installed", "gen/UnusedScript.sml"]
outputs = ["gen/UnusedScript.sml"]

[[generate]]
name = "shim-data"
command = ["sh", "-c", "printf generated > shim/src/generated.txt"]
outputs = ["shim/src/generated.txt"]

[actions.DepTheory]
extra_deps = ["shim/src/generated.txt"]
TOML
cat > "$dep_project/src/DepScript.sml" <<'SML'
Theory Dep
Theorem dep_thm: T
Proof ACCEPT_TAC TRUTH
QED
SML
printf '%s\n' ordinary > "$dep_project/shim/src/ordinary.txt"
ln -s generated.txt "$dep_project/shim/src/linked.txt"
for input in ordinary generated linked; do
  name=${input^}Input
  cat > "$dep_project/shim/src/${name}Script.sml" <<SML
Theory $name
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["$input.txt"];
SML
done
mkdir "$dep_project/shim/src/nested"
cat > "$dep_project/shim/src/nested/DiscoveredScript.sml" <<'SML'
Theory Discovered
SML
dep_rev=$(init_git_repo "$dep_project")
write_simple_project "$consumer_project" generator-consumer
mkdir "$consumer_project/shims"
cat > "$consumer_project/shims/generator-shim.toml" <<'TOML'
[holbuild]
minimum_version = "0.10.0"

[project]
name = "generator-shim"

[build]
members = ["src"]
TOML
cat > "$consumer_project/shims/nested.toml" <<'TOML'
[holbuild]
minimum_version = "0.10.0"

[project]
name = "nested"

[build]
members = ["gen"]

[[generate]]
name = "unused"
command = ["false"]
outputs = ["gen/NestedUnusedScript.sml"]
TOML
cat >> "$consumer_project/holproject.toml" <<TOML

[dependencies.generator-dependency]
git = "$dep_project"
rev = "$dep_rev"

[dependencies.generator-shim]
from = "generator-dependency"
path = "./shim"
manifest = "shims/generator-shim.toml"

[dependencies.nested]
from = "generator-dependency"
path = "./shim/src/nested"
manifest = "shims/nested.toml"
TOML
cat > "$consumer_project/src/ConsumerScript.sml" <<'SML'
Theory Consumer
Ancestors Dep
Theorem consumer_thm: T
Proof ACCEPT_TAC dep_thm
QED
SML
(cd "$consumer_project" && "$HOLBUILD_BIN" build ConsumerTheory) > "$tmpdir/generator-consumer.log"
require_file "$consumer_project/.holbuild/obj/src/ConsumerTheory.dat"
if find "$consumer_project/.holbuild/packages" -path '*/gen/UnusedScript.sml' -print -quit | grep -q .; then
  echo "consumer build ran an unreachable generator from a dependency" >&2
  exit 1
fi

require_file "$consumer_project/.holbuild/src/generator-dependency/shim/src/generated.txt"
(cd "$consumer_project" && "$HOLBUILD_BIN" plan --json OrdinaryInputTheory GeneratedInputTheory LinkedInputTheory DiscoveredTheory) > "$tmpdir/shim.json"
PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}" python3 - "$tmpdir/shim.json" <<'PY'
from machine_plan import load_plan
from pathlib import Path
import sys

plan = load_plan(Path(sys.argv[1]).read_bytes())
descriptors = {node["id"]: node["descriptor"] for node in plan["nodes"]}
assert f'\nG\x01{plan["plan_deps_key"]}\n' in descriptors["OrdinaryInputTheory"]
assert f'\nG\x01{plan["plan_deps_key"]}\n' in descriptors["DiscoveredTheory"]
assert descriptors["GeneratedInputTheory"] is None
assert descriptors["LinkedInputTheory"] is None
PY

data_project=$tmpdir/generated-data-project
write_simple_project "$data_project" generated_data
cat >> "$data_project/holproject.toml" <<'TOML'

[actions.ATheory]
extra_deps = ["data/generated.txt"]

[[generate]]
name = "make-data"
command = ["sh", "-c", "mkdir -p data; printf generated > data/generated.txt"]
outputs = ["data/generated.txt"]

[[generate]]
name = "make-inline-data"
command = ["sh", "-c", "mkdir -p data; printf inline > data/inline-generated.txt"]
outputs = ["data/inline-generated.txt"]
TOML
cat > "$data_project/src/AScript.sml" <<'SML'
Theory A
Theorem generated_data_input: T
Proof ACCEPT_TAC TRUTH
QED
SML
cat > "$data_project/src/BScript.sml" <<'SML'
Theory B
fun holbuild_extra_deps (_ : string list) = ()
val () = holbuild_extra_deps ["../data/inline-generated.txt"];
Theorem inline_generated_data_input: T
Proof ACCEPT_TAC TRUTH
QED
SML
(cd "$data_project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/generated-data.log"
require_file "$data_project/data/generated.txt"
require_file "$data_project/.holbuild/obj/src/ATheory.dat"
[[ ! -e "$data_project/data/inline-generated.txt" ]] || {
  echo "manifest extra dependency ran an unrelated inline-data generator" >&2
  exit 1
}
(cd "$data_project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/inline-generated-data.log"
require_file "$data_project/data/inline-generated.txt"
require_file "$data_project/.holbuild/obj/src/BTheory.dat"

bad_project=$tmpdir/bad-project
mkdir -p "$bad_project/scripts"
cat > "$bad_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "bad_generated_source"

[build]
members = ["gen"]

[[generate]]
name = "bad"
command = ["python3", "scripts/missing_output.py"]
outputs = ["gen/MissingScript.sml"]
TOML
cat > "$bad_project/scripts/missing_output.py" <<'PY'
# Intentionally produces no declared output.
PY
bad_log=$tmpdir/bad.log
if (cd "$bad_project" && "$HOLBUILD_BIN" build MissingTheory) > "$bad_log" 2>&1; then
  echo "generator with missing declared output unexpectedly succeeded" >&2
  exit 1
fi
require_grep "did not produce declared output: gen/MissingScript.sml" "$bad_log"

unknown_dep_project=$tmpdir/unknown-dep-project
mkdir -p "$unknown_dep_project"
cat > "$unknown_dep_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "unknown_dep"

[build]
members = []

[[generate]]
name = "gen"
deps = ["missing"]
command = ["true"]
outputs = ["gen/out.txt"]
TOML
unknown_dep_log=$tmpdir/unknown-dep.log
if (cd "$unknown_dep_project" && "$HOLBUILD_BIN" build --dry-run) > "$unknown_dep_log" 2>&1; then
  echo "generator with unknown dependency unexpectedly succeeded" >&2
  exit 1
fi
require_grep "generator gen depends on unknown generator missing" "$unknown_dep_log"

cycle_project=$tmpdir/cycle-project
mkdir -p "$cycle_project"
cat > "$cycle_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "cycle"

[build]
members = []

[[generate]]
name = "a"
deps = ["b"]
command = ["true"]
outputs = ["gen/a.txt"]

[[generate]]
name = "b"
deps = ["a"]
command = ["true"]
outputs = ["gen/b.txt"]
TOML
cycle_log=$tmpdir/cycle.log
if (cd "$cycle_project" && "$HOLBUILD_BIN" build --dry-run) > "$cycle_log" 2>&1; then
  echo "generator cycle unexpectedly succeeded" >&2
  exit 1
fi
require_grep "generator dependency cycle" "$cycle_log"

# Ready generators retain FIFO manifest order: work unblocked by first must not
# leapfrog independent work which was already ready.
order_project=$tmpdir/order-project
mkdir -p "$order_project/scripts" "$order_project/data"
write_simple_project "$order_project" generator_order
cat >> "$order_project/holproject.toml" <<'TOML'

[actions.ATheory]
extra_deps = ["gen/dependent.txt"]

[[generate]]
name = "first"
command = ["python3", "scripts/record.py", "data/order", "gen/first.txt", "first"]
outputs = ["gen/first.txt"]

[[generate]]
name = "dependent"
deps = ["first", "independent"]
command = ["python3", "scripts/record.py", "data/order", "gen/dependent.txt", "dependent"]
outputs = ["gen/dependent.txt"]

[[generate]]
name = "independent"
command = ["python3", "scripts/record.py", "data/order", "gen/independent.txt", "independent"]
outputs = ["gen/independent.txt"]
TOML
cat > "$order_project/src/AScript.sml" <<'SML'
Theory A
Theorem generator_order: T
Proof ACCEPT_TAC TRUTH
QED
SML
cat > "$order_project/scripts/record.py" <<'PY'
from pathlib import Path
import sys
log, output, name = map(Path, sys.argv[1:])
log.parent.mkdir(parents=True, exist_ok=True)
log.write_text((log.read_text() if log.exists() else "") + name.name + "\n")
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(name.name + "\n")
PY
(cd "$order_project" && "$HOLBUILD_BIN" build --dry-run ATheory) > "$tmpdir/order.log"
expected_order=$'first\nindependent\ndependent'
actual_order=$(cat "$order_project/data/order")
[[ "$actual_order" = "$expected_order" ]] || {
  printf 'generator execution order was %s, expected %s\n' "$actual_order" "$expected_order" >&2
  exit 1
}
