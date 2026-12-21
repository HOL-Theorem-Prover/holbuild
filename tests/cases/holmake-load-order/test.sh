#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

# A theory loads its dependencies in the order Holmake does: sorted by
# directory, then file name, HOL's directories first, then each package's
# by tier.  The header's order doesn't matter.  Load order is observable:
# a library that registers data when a theory loads (cv_compute's cv_rep
# theorems, say) keeps the last registration.  A worker restores the same
# order as the local build.

tmpdir=$(make_temp_dir)
trap 'cleanup_test_server "$tmpdir" "${server_pid:-}" "$?"' EXIT
unset HOLBUILD_REMOTE_CACHE_URL

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"

# sortingTheory is built from HOL's sources (package hol, src/sort) but sits
# in sigobj in a Holmake build, so it sorts with sumTheory by name.
#
# Package dep keeps its theory in a/, which sorts before HOL's sigobj but
# loads after it: dep is a package, HOL comes first.  dep and zdep are both
# one level above HOL, as packages taken from HOL's tree count as HOL, so
# they load by name.
dep=$tmpdir/dep
mkdir -p "$dep/a" "$dep/shims"
cat > "$dep/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "dep"

[build]
members = ["a"]

[dependencies.holexamples]
from = "hol"
path = "."
manifest = "shims/holexamples.toml"
TOML
printf '%s\n' fixture > "$dep/a/message.txt"
cat > "$dep/a/depScript.sml" <<'SML'
Theory dep

fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["message.txt"];

Theorem dep_thm:
  T
Proof
  simp[]
QED
SML
zdep=$tmpdir/zdep
mkdir -p "$zdep/a"
cat > "$zdep/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "zdep"

[build]
members = ["a"]
TOML
cat > "$zdep/a/zdepScript.sml" <<'SML'
Theory zdep

Theorem zdep_thm:
  T
Proof
  simp[]
QED
SML

project=$tmpdir/project
mkdir -p "$project/src/a" "$project/src/b" "$project/src/top" "$project/shims"
write_simple_project "$project" order
cat >> "$project/holproject.toml" <<'TOML'

[dependencies.dep]
git = "https://example.invalid/dep.git"
rev = "1111111111111111111111111111111111111111"

[dependencies.zdep]
git = "https://example.invalid/zdep.git"
rev = "2222222222222222222222222222222222222222"

[dependencies.holexamples]
from = "hol"
path = "."
manifest = "shims/holexamples.toml"
TOML
cat > "$project/.holconfig.toml" <<'TOML'
[overrides.dep]
path = "../dep"

[overrides.zdep]
path = "../zdep"
TOML
cat > "$project/shims/holexamples.toml" <<'TOML'
[holbuild]
minimum_version = "0.10.0"

[project]
name = "holexamples"

[build]
members = ["examples/countchars"]
TOML
cp "$project/shims/holexamples.toml" "$dep/shims/holexamples.toml"
cat > "$project/src/a/yScript.sml" <<'SML'
Theory y

Theorem y_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/b/bScript.sml" <<'SML'
Theory b

Theorem b_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/b/aLib.sml" <<'SML'
structure aLib =
struct
  val a = true
end
SML
# The header names its dependencies out of order.
header='Ancestors b countchars y zdep sum dep sorting arithmetic
Libs aLib'
cat > "$project/src/top/useScript.sml" <<SML
Theory use
$header

val _ = aLib.a;

Theorem use_thm:
  T
Proof
  simp[]
QED
SML
cat > "$project/src/top/failScript.sml" <<SML
Theory fail
$header

val _ = raise Fail "keep the stage for preload inspection";
SML

expected='countcharsTheory
arithmeticTheory
sortingTheory
sumTheory
depTheory
zdepTheory
yTheory
aLib
bTheory'

# The names a file's loads end in, in order, restricted to the expected ones.
loaded_names() {
  grep -oE "$1" "$2" | sed -E 's/.*"([^"]*)".*/\1/; s/.* //' | xargs -n1 basename |
    grep -xF -f <(printf '%s\n' "$expected") || true
}
check_order() {
  local what=$1 actual=$2 want=${3:-$expected}
  if [[ "$actual" != "$want" ]]; then
    echo "$what loads in the wrong order:" >&2
    echo "$actual" >&2
    exit 1
  fi
}
manifest_names() {
  xargs -n1 basename < "$1" | sed 's/\.sml$//' | grep -xF -f <(printf '%s\n' "$expected") || true
}

# A pipelined build's data can differ from a plain build's in its proofs'
# dependencies (metis's search), so the local build compared below with the
# worker's builds plainly.
link_hol_toolchain_cache "$tmpdir/local"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json useTheory) > "$tmpdir/plan.json"
python3 - "$tmpdir/plan.json" "$dep" <<'PYTEST'
import hashlib
from machine_plan import load_plan
from pathlib import Path
import sys

plan, dep = map(Path, sys.argv[1:])
graph = load_plan(plan.read_text())
nodes = {node["id"]: node for node in graph["nodes"]}
records = {row["key"]: row for row in graph["records"]}

def sources(name):
    node = nodes[name]
    return [records[key]["facts"]["file"] for key in [node["key"], *node["libraries"]]
            if records[key]["facts"] is not None]

def extra_inputs(name):
    node = nodes[name]
    return [entry for key in [node["key"], *node["libraries"]] for entry in records[key]["extra_inputs"]]


for node in nodes.values():
    assert not Path(node["stem"]).is_absolute() and ".." not in Path(node["stem"]).parts, node
for entry, path in (
    (sources("depTheory")[0], dep / "a/depScript.sml"),
    (extra_inputs("depTheory")[0], dep / "a/message.txt"),
):
    actual = Path(entry["path"])
    assert actual == path.resolve(), entry
    assert entry["sha256"] == hashlib.sha256(actual.read_bytes()).hexdigest(), entry
for theory in ("countcharsTheory", "sortingTheory"):
    assert sources(theory) == [], sources(theory)
assert nodes["useTheory"]["descriptor"] is None
assert {file["path"] for file in sources("useTheory")} == {
    "src/top/useScript.sml", "src/b/aLib.sml",
}
PYTEST
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local HOLBUILD_PIPELINE=off "$HOLBUILD_BIN" build useTheory) > "$tmpdir/local.log" 2>&1 ||
  { cat "$tmpdir/local.log" >&2; exit 1; }

# The object manifests: the script's direct loads, and the generated
# theory's parents (HOL drops the ones that are ancestors of others, here
# arithmetic, sorting and sum; aLib is only the script's).
check_order "useScript.uo" "$(manifest_names "$project/.holbuild/obj/src/top/useScript.uo")"
check_order "useTheory.uo" "$(manifest_names "$project/.holbuild/obj/src/top/useTheory.uo")" 'countcharsTheory
depTheory
zdepTheory
yTheory
bTheory'

# The preload a theory's stage loads.
if (cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" build --skip-checkpoints failTheory) \
     > "$tmpdir/fail.log" 2>&1; then
  echo "failTheory build unexpectedly succeeded" >&2
  exit 1
fi
preload=$(find "$project/.holbuild/stage" -name holbuild-preload.sml -print | head -n 1)
[[ -n "$preload" ]] || { echo "missing failTheory preload" >&2; cat "$tmpdir/fail.log" >&2; exit 1; }
check_order "the preload" "$(loaded_names 'HolbuildRuntime.load "[^"]*"' "$preload")"

# The worker gets the order: its spec's preload loads in it, and each
# dependency carries its order key, which the worker sorts restored
# manifests by.
link_hol_toolchain_cache "$tmpdir/client"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/client "$HOLBUILD_BIN" --remote-cache "$remote_url" \
   action-spec --upload useTheory) > "$tmpdir/batch.txt"
spec=$(action_field "$tmpdir/batch.txt" order:useTheory 4)
spec_path=$project/.holbuild/action-specs/$spec
require_file "$spec_path"
check_order "the spec's preload" "$(loaded_names '^load [a-z]* .*' "$spec_path")"
require_grep '^order holexamples:countcharsTheory 0 \. examples/countchars$' "$spec_path"
require_grep '^order hol:sortingTheory 0 \. sigobj$' "$spec_path"
require_grep '^order dep:depTheory 1 dep a$' "$spec_path"
require_grep '^order zdep:zdepTheory 1 zdep a$' "$spec_path"
require_grep '^order order:bTheory 2 order src/b$' "$spec_path"
require_grep '^order order:aLib 2 order src/b$' "$spec_path"

# Each action the worker builds gives the local build's bytes.
link_hol_toolchain_cache "$tmpdir/worker"
mkdir -p "$tmpdir/cwd"
while read -r _ key _ spec target; do
  (cd "$tmpdir/cwd" && HOLBUILD_CACHE=$tmpdir/worker "$HOLBUILD_BIN" --remote-cache "$remote_url" \
     exec-action "$spec" --cache-limit-gb 1000 --result "$tmpdir/result") > "$tmpdir/worker.log" 2>&1 ||
    { echo "worker failed on $target" >&2; cat "$tmpdir/worker.log" "$tmpdir/result" >&2; exit 1; }
  require_grep '^status=built$' "$tmpdir/result"
  if ! diff <(grep '^blob ' "$tmpdir/worker/actions/$key/manifest") \
            <(grep '^blob ' "$tmpdir/local/actions/$key/manifest") >&2; then
    echo "$target: the worker's outputs (<) differ from the local build's (>)" >&2
    exit 1
  fi
done < <(grep '^action ' "$tmpdir/batch.txt")

# The portable target's mixed closure is independent of the other selected
# target's local path override. Its Git dependency needs the checkout table.
git_dep=$tmpdir/git-dependency
write_simple_project "$git_dep" retrieved
write_action_theorem "$git_dep" Retrieved bool retrieved_true 'simp[]'
printf '%s\n' fixture > "$git_dep/src/input.txt"
cat >> "$git_dep/src/RetrievedScript.sml" <<'SML'
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["input.txt"];
SML
rev=$(init_git_repo "$git_dep")
cat >> "$project/holproject.toml" <<TOML

[dependencies.retrieved]
git = "$git_dep"
rev = "$rev"
TOML
cat > "$project/src/top/portableScript.sml" <<'SML'
Theory portable
Ancestors Retrieved
Libs permLib

fun holbuild_extra_outputs (_ : string list) = ();
val _ = holbuild_extra_outputs ["portable.out"];
val _ = Theory.add_ML_dependency "perm\
  \Lib";
SML
store=$tmpdir/plan-tables
mkdir -p "$store/plan-deps"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json \
  --plan-deps-out "$store/deps" portableTheory depTheory) > "$store/plan.json"
key=$(python3 - "$store" <<'PYTEST'
from machine_plan import load_plan
from pathlib import Path
import sys

store = Path(sys.argv[1])
plan = load_plan((store / "plan.json").read_bytes())
nodes = {node["id"]: node for node in plan["nodes"]}
key = plan["plan_deps_key"]
assert nodes["depTheory"]["descriptor"] is None
assert f"\nG\x01{key}\n" in nodes["RetrievedTheory"]["descriptor"]
portable = nodes["portableTheory"]["descriptor"]
assert "\nG\x01\n" in portable
assert "$HOLDIR/" in nodes["sortingTheory"]["descriptor"]
assert any("$HOLDIR/" in row for _, row in plan["load_index"]["owners"])
(store / "descriptor").write_text(portable)
print(key)
PYTEST
)
mv "$store/deps" "$store/plan-deps/$key"
(
  cd "$HOLBUILD_ROOT"
  PLAN_TEST_ROOT="$project" PLAN_TEST_HOLDIR="$HOLDIR" PLAN_TEST_STORE="$store" PLAN_TEST_KEY="$key" \
    poly -q --error-exit < "$SCRIPT_DIR/verify-plan-deps.sml"
)

ln -s ../.holbuild/src/retrieved/src/input.txt "$project/src/CheckoutAlias.txt"
ln -s ../../dep/a/message.txt "$project/src/OverrideAlias.txt"
checkout=$(cd "$project/.holbuild/src/retrieved" && pwd -P)
ln -s "$checkout/src/input.txt" "$project/src/AbsoluteAlias.txt"
relative_input=$(python3 -c 'import os, sys; print(os.path.relpath(sys.argv[1], os.path.realpath(sys.argv[2])))' \
  "$checkout/src/input.txt" "$project/src")
ln -s "$relative_input" "$project/src/RelativeCacheAlias.txt"
mkdir "$project/data"
printf '%s\n' fixture > "$project/data/input.txt"
ln -s ../../project/data "$dep/a/back"
ln -s ../dep/a/back "$project/shared"
ln -s "$tmpdir/local" "$project/data/cache"
ln -s ../shared/input.txt "$project/src/RoundTripAlias.txt"
for name in CheckoutAlias OverrideAlias AbsoluteAlias RelativeCacheAlias RoundTripAlias; do
  cat > "$project/src/${name}Script.sml" <<SML
Theory $name
fun holbuild_extra_deps (_ : string list) = ();
val _ = holbuild_extra_deps ["$name.txt"];
SML
done
(cd "$project" && "$HOLBUILD_BIN" --cache-dir "$project/shared/cache" plan --json \
  CheckoutAliasTheory OverrideAliasTheory AbsoluteAliasTheory RelativeCacheAliasTheory RoundTripAliasTheory) \
  > "$store/aliases.json"
python3 - "$store/aliases.json" <<'PYTEST'
from machine_plan import load_plan
from pathlib import Path
import sys

plan = load_plan(Path(sys.argv[1]).read_bytes())
descriptors = {node["id"]: node["descriptor"] for node in plan["nodes"]}
assert f'\nG\x01{plan["plan_deps_key"]}\n' in descriptors["CheckoutAliasTheory"]
assert descriptors["OverrideAliasTheory"] is None
assert descriptors["AbsoluteAliasTheory"] is None
assert descriptors["RelativeCacheAliasTheory"] is None, "relative alias bypasses the managed checkout"
assert descriptors["RoundTripAliasTheory"] is None, "cache alias hides an out-of-root override"
PYTEST

link_hol_toolchain_cache "$dep/cache"
(cd "$project" && HOLBUILD_CACHE=$dep/cache "$HOLBUILD_BIN" plan --json RetrievedTheory OverrideAliasTheory) \
  > "$store/override-cache.json"

mv "$project/.holbuild/src" "$project/.holbuild/checkouts"
ln -s checkouts "$project/.holbuild/src"
ln -sf ../.holbuild/checkouts/retrieved/src/input.txt "$project/src/RelativeCacheAlias.txt"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json \
  RetrievedTheory CheckoutAliasTheory RelativeCacheAliasTheory) > "$store/symlinked-mount.json"

mv "$project/.holbuild" "$project/_build"
ln -s _build "$project/.holbuild"
ln -sf ../_build/checkouts/retrieved/src/input.txt "$project/src/RelativeCacheAlias.txt"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json \
  RetrievedTheory CheckoutAliasTheory RelativeCacheAliasTheory) > "$store/relative-build-state.json"

mv "$project/_build" "$tmpdir/build-state"
rm "$project/.holbuild"
ln -s "$tmpdir/build-state" "$project/.holbuild"
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json \
  RetrievedTheory CheckoutAliasTheory) > "$store/absolute-build-state.json"

cat >> "$project/holproject.toml" <<'TOML'

[[generate]]
name = "unused"
command = ["false"]
outputs = ["src/UnusedScript.sml"]
TOML
(cd "$project" && HOLBUILD_CACHE=$tmpdir/local "$HOLBUILD_BIN" plan --json RetrievedTheory) > "$store/generator.json"
python3 - "$store" <<'PYTEST'
from machine_plan import load_plan
from pathlib import Path
import sys

store = Path(sys.argv[1])
missing = []
for layout, requested, excluded in (
    ("generator", ("RetrievedTheory",), ()),
    ("override-cache", ("RetrievedTheory",), ("OverrideAliasTheory",)),
    ("symlinked-mount", ("RetrievedTheory", "CheckoutAliasTheory"), ("RelativeCacheAliasTheory",)),
    ("relative-build-state", ("RetrievedTheory", "CheckoutAliasTheory"), ("RelativeCacheAliasTheory",)),
    ("absolute-build-state", ("RetrievedTheory", "CheckoutAliasTheory"), ()),
):
    plan = load_plan((store / f"{layout}.json").read_bytes())
    descriptors = {node["id"]: node["descriptor"] for node in plan["nodes"]}
    checkout_row = f'\nG\x01{plan["plan_deps_key"]}\n'
    missing.extend(f"{layout}/{target}" for target in requested if checkout_row not in (descriptors[target] or ""))
    assert all(descriptors[target] is None for target in excluded), layout
assert not missing, missing
PYTEST
