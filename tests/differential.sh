#!/usr/bin/env bash
# Runs the same builds with two holbuild binaries, each with its own cold
# cache, and compares exit status, stdout, stderr, key dumps (portable and
# real toolchain key) and what each writes under .holbuild. A case passes
# when both match, or, for a case marked REFUSABLE=1, when NEW refuses it as
# not supported by this build yet; once NEW supports it, drop the mark.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export HOLBUILD_ROOT="$ROOT"
export HOLBUILD_TEST_GLOBAL_CACHE="${HOLBUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/holbuild}"
unset HOLBUILD_CACHE
# Both sides build cold: neither reads from nor publishes to a remote cache or
# exec service configured in the machine's environment.
for remote_var in $(compgen -e HOLBUILD_REMOTE_); do
  unset "$remote_var"
done

# shellcheck source=lib.sh
source "$ROOT/tests/lib.sh"

if [[ $# -ne 2 && ( $# -ne 4 || ${3:-} != --fleet-toolchain ) ]]; then
  echo "usage: tests/differential.sh BASE_HOLBUILD NEW_HOLBUILD [--fleet-toolchain ENTRY]" >&2
  exit 2
fi
BASE_BIN=$(realpath "$1")
NEW_BIN=$(realpath "$2")
FLEET_TOOLCHAIN=${4:-}
TMP=$(make_temp_dir)
trap 'cleanup_pids TERM "${server_pid:-}"; cleanup_temp_dir "$TMP"' EXIT
UNSUPPORTED="not supported by this build yet"
failed=0
refused=0

# project NAME [BUILD-SECTION]: a fresh project, its sources under src/.
project() {
  P="$TMP/projects/$1"
  mkdir -p "$P/src"
  { write_schema2_prelude; printf '[project]\nname = "%s"\n\n%s\n' "$1" "${2:-[build]
members = [\"src\"]}"; } > "$P/holproject.toml"
}

module() { # FILE NAME [BODY]
  mkdir -p "$(dirname "$P/$1")"
  printf 'structure %s = struct %s end\n' "$2" "${3:-val x = 1}" > "$P/$1"
}

# run SIDE BIN OUT [SUBDIR] [ARGS...]: builds in place, keeping .holbuild.
run() {
  local side=$1 bin=$2 out=$3 sub=$4
  shift 4
  mkdir -p "$out"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$P/$sub" || exit
    HOLBUILD_DUMP_KEYS="$out/portable.keys" HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY=golden-toolchain-v1 \
      "$bin" -j"${BUILD_JOBS:-1}" "$@" > "$out/stdout" 2> "$out/stderr"
    echo "exit=$?" > "$out/status"
  )
  sed -i -E 's/finished in [0-9.]+s/finished/; s/"elapsed_ms":[0-9]+/"elapsed_ms":0/; s/elapsed=[0-9.]+s/elapsed=0s/' "$out/stdout"
  sed -i -E 's/^(holbuild hol-phases [a-z]+)=[0-9]+$/\1=TIME/' "$out/stderr"
  sed -i -e "s|$P|PROJECT|g" -e "s|$TMP/cache-$side|CACHE|g" "$out/stdout" "$out/stderr"
  for dir in obj dep generate; do
    if [[ -d "$P/.holbuild/$dir" ]]; then cp -R "$P/.holbuild/$dir" "$out/$dir"; fi
    for package in "$P/.holbuild/packages/"*; do
      if [[ -d "$package/$dir" ]]; then
        local dest="$out/packages/${package##*/}"
        mkdir -p "$dest"
        cp -R "$package/$dir" "$dest/$dir"
      fi
    done
  done
}

verdict() { # NAME BASE-OUT NEW-OUT
  if diff -r -u "$2" "$3" > "$TMP/$1.diff"; then
    echo "ok          $1"
  elif [[ ${REFUSABLE:-} == 1 && $(cat "$3/status") != exit=0 ]] && grep -q "$UNSUPPORTED" "$3/stderr"; then
    echo "refused     $1: $(tail -n 1 "$3/stderr")"
    refused=$((refused + 1))
  else
    echo "DIFFERENT   $1"
    head -n 60 "$TMP/$1.diff"
    failed=1
  fi
}

# compare NAME [SUBDIR] [ARGS...]: one build from clean on each side.
compare() {
  local name=$1 sub=${2:-.}
  shift 2 || shift $#
  local out="$TMP/out/$name"
  rm -rf "$P/.holbuild"
  run base "$BASE_BIN" "$out/base" "$sub" build "$@"
  if [[ $(cat "$out/base/status") == exit=0 ]]; then
    (use_case_cache "$TMP/cache-base"; cd "$P/$sub" && HOLBUILD_DUMP_KEYS="$out/base/real.keys" "$BASE_BIN" -j"${BUILD_JOBS:-1}" build "$@" > /dev/null 2>&1)
  fi
  rm -rf "$P/.holbuild"
  run new "$NEW_BIN" "$out/new" "$sub" build "$@"
  if [[ $(cat "$out/new/status") == exit=0 ]]; then
    (use_case_cache "$TMP/cache-new"; cd "$P/$sub" && HOLBUILD_DUMP_KEYS="$out/new/real.keys" "$NEW_BIN" -j"${BUILD_JOBS:-1}" build "$@" > /dev/null 2>&1)
  fi
  verdict "$name" "$out/base" "$out/new"
}

# Commands with no build to repeat.
compare_cli() {
  local name=$1
  shift
  local out="$TMP/out/$name"
  run base "$BASE_BIN" "$out/base" . "$@"
  run new "$NEW_BIN" "$out/new" . "$@"
  verdict "$name" "$out/base" "$out/new"
}

project cli
module src/A.sml A
compare_cli mistyped-command-help biuld --help
compare_cli context-unknown-option context --unknown
compare_cli watch-dry-run build --watch --dry-run
compare_cli watch-repl-on-failure build --watch --repl-on-failure
compare_cli watch-json --json build --watch
compare_cli deprecated-new-ir build --new-ir --watch --dry-run
compare_cli deprecated-new-ir-json --json build --new-ir --watch
compare_cli deprecated-trace-steps build --dry-run --goalfrag-trace
compare_cli deprecated-trace-steps-json --json build --goalfrag-trace
compare_cli deprecated-skip-steps build --skip-goalfrag --tactic-timeout 0 A
compare_cli deprecated-proof-flag-order build --skip-goalfrag --new-ir A
compare_cli archive-modes export --closure --sources-only -o out.hbx
compare_cli archive-import-usage import
compare_cli check-selector check --fingerprint MissingTheory:theorem
compare_cli check-option-after-theory check MissingTheory --fingerprint
compare_cli check-remote-only-needs-url check --remote-only MissingTheory
compare_cli check-remote-no-detach check --detach MissingTheory
compare_cli execution-plan-usage execution-plan
compare_cli artifact-image-usage heap
compare_cli artifact-remote-only-needs-url heap --remote-only NAME
compare_cli artifact-remote-no-attach executable --attach batch NAME
compare_cli mistyped-cache-command cache gcc
compare_cli cached-buildhol buildhol
printf 'val _ = print "session ok\\n";\n' > "$P/session.sml"
compare_cli run-script run session.sml

project plan-inspection
cat > "$P/src/PlanScript.sml" <<'SML'
Theory Plan
Ancestors bool
Theorem truth_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
compare_cli execution-plan-proof execution-plan PlanTheory:truth_thm
compare_cli execution-plan-name execution-plan PlanTheory:theorem:truth_thn


project plain-sml
module src/A.sml A
module src/sub/B.sml B 'val y = A.x + 1'
module src/C.sml C 'open listTheory val z = B.y'
printf 'val _ = load "bossLib";\nstructure D = struct val t = boolLib.TRUTH val c = C.z end\n' > "$P/src/D.sml"
compare plain-sml
compare plain-sml-targets . D sub/B.sml
compare plain-sml-dry-run . --dry-run D
compare plain-sml-json . --json D
HOLBUILD_STATUS=1 COLUMNS=120 compare plain-sml-status . D
compare plain-sml-path-from-subdir src ../src/C.sml

project order
module src/a/M1.sml M1
module src/a-b/M2.sml M2 'val x = M1.x'
module src/a/c/M3.sml M3
module src/B/M4.sml M4 'val x = M3.x'
module src/aM5.sml aM5
module src/Zm.sml Zm
printf 'val _ = load "bossLib";\nval _ = load "M3";\nstructure Top = struct open listTheory boolLib val v = M1.x + M2.x + M3.x + M4.x + aM5.x + Zm.x val t = pairTheory.PAIR val u = Lib.I end\n' > "$P/src/Top.sml"
compare order
compare order-targets . Top M2
compare unknown-target . Tpo

project default-members '[build]'
module A.sml A
module sub/B.sml B 'val y = A.x'
compare default-members

project roots '[build]
members = ["src"]
roots = ["src/A"]'
module src/A.sml A
module src/Z.sml Z
compare roots
compare roots-from-subdir src

project grouped-roots '[build]
members = ["src"]
roots = ["@libs"]
root_groups = ["other"]

[build.groups.libs]
include = ["src/lib"]
exclude_globs = ["*Ignored.sml"]

[build.groups.other]
include_globs = ["src/Other.sml"]'
module src/lib/Foo.sml Foo
module src/lib/Ignored.sml Ignored
module src/Other.sml Other
module src/NotRoot.sml NotRoot
compare grouped-roots
compare group-target . @libs
compare unknown-group . @missing

project root-with-a-dot '[build]
members = ["src"]
roots = ["src/Mod.v2"]'
module src/Mod.sml Mod
compare root-with-a-dot

project missing-member '[build]
members = ["src", "nosuch"]'
module src/A.sml A
compare missing-member

project exclude-glob '[build]
members = ["src"]
exclude = ["src/*Old.sml"]'
module src/A.sml A
module src/AOld.sml AOld
compare exclude-glob

for case in trailing-slash:src/old/ dot-component:./src/old; do
  project exclude-spelling '[build]
members = ["src"]
exclude = ["'"${case#*:}"'"]'
  module src/A.sml A
  module src/old/O.sml O
  compare "exclude-${case%%:*}"
done

project hol
module src/A.sml A
compare named-hol

project local-config
module src/A.sml A
module src/Skip.sml Skip
printf '[build]\nexclude = ["src/Skip.sml"]\n' > "$P/.holconfig.toml"
compare local-config

project remote-cache-local-config
module src/A.sml A
cat > "$P/.holconfig.toml" <<'TOML'
[remote_cache]
url = "http://127.0.0.1:9"
curl_config = "not-read-offline.conf"
[gc]
auto = false
cache_gb = 2
project_builds = 5
TOML
compare offline-project-cache-config . --offline

for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  run "$side" "$bin" "$TMP/out/offline-explicit-cache/$side" . \
    --offline --remote-cache http://127.0.0.1:9 build
done
verdict offline-explicit-cache "$TMP/out/offline-explicit-cache/base" "$TMP/out/offline-explicit-cache/new"

project symlink
module src/A.sml A
ln -s "$P" "$TMP/symlink-link"
compare symlinked-source-dir . --source-dir "$TMP/symlink-link"

project original-directory
module src/A.sml A
mkdir "$P/other"
printf '[invalid]\n' > "$P/other/holbuild.toml"
(
  export HOLBUILD_ORIG_CWD="$P"
  compare original-directory other A
)

project cycle
module src/A.sml A 'val x = B.y'
module src/B.sml B 'val y = A.x'
compare cycle

project unresolved
printf 'val _ = load "NoSuchLib";\nstructure A = struct val x = 1 end\n' > "$P/src/A.sml"
compare unresolved-load
module src/A.sml A 'val x = nosuchTheory.foo'
compare unknown-theory-mention

project signature
printf 'signature Foo = sig val x : int end\n' > "$P/src/Foo.sig"
module src/Foo.sml Foo
compare signature-by-path . src/Foo.sml
compare signature-by-name . Foo
compare signature-file . src/Foo.sig
module src/A.sml A 'val x = Foo.x'
module src/Z.sml Z
module src/Consumer.sml Consumer 'open listTheory val x = Foo.x + A.x + Z.x'
compare signature-load-order . Consumer

project split-signature
mkdir -p "$P/src/a" "$P/src/z"
printf 'signature Foo = sig type t = A.t end\n' > "$P/src/a/Foo.sig"
module src/a/A.sml A 'type t = int'
module src/z/Foo.sml Foo 'type t = int val x = 1'
module src/a/Consumer.sml Consumer 'open listTheory val x = Foo.x + Z.x'
module src/z/Z.sml Z
compare split-signature-load-order . Consumer

project checkout-and-shim
dep_repo="$TMP/dep-repo"
mkdir -p "$dep_repo"/src "$dep_repo"/extra
printf '[project]\nname = "dep"\n[build]\nmembers = ["src"]\n' > "$dep_repo/holproject.toml"
printf 'structure Dependency = struct val x = 1 end\n' > "$dep_repo/src/Dependency.sml"
printf 'structure Extra = struct val x = Dependency.x + 1 end\n' > "$dep_repo/extra/Extra.sml"
dep_rev=$(init_git_repo "$dep_repo")
cat >> "$P/holproject.toml" <<TOML

[dependencies.dep]
git = "$dep_repo"
rev = "$dep_rev"

[dependencies.extra]
from = "dep"
path = "extra"
manifest = "extra.toml"
TOML
printf '[project]\nname = "extra"\n' > "$P/extra.toml"
module src/Consumer.sml Consumer 'val x = Extra.x'
compare checkout-and-shim . Consumer
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  run "$side" "$bin" "$TMP/out/dependency-context/$side" . context
done
verdict dependency-context "$TMP/out/dependency-context/base" "$TMP/out/dependency-context/new"

cat > "$P/.holconfig.toml" <<'TOML'
[overrides.dep]
path = "${DIFFERENTIAL_DEP}"
TOML
export DIFFERENTIAL_DEP="$dep_repo"
compare checkout-override . Consumer
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  run "$side" "$bin" "$TMP/out/override-context/$side" . context
done
verdict override-context "$TMP/out/override-context/base" "$TMP/out/override-context/new"
unset DIFFERENTIAL_DEP

project generator-and-action-inputs
module src/A.sml A
cat > "$P/mk-module" <<'SH'
#!/bin/sh
set -eu
printf 'structure Generated = struct val x = 1 end\n' > "src/$1.sml"
SH
printf 'declared library input\n' > "$P/scratch.txt"
cat >> "$P/holproject.toml" <<'TOML'

[generate_templates.module]
command = ["sh", "mk-module", "{file}"]
inputs = ["mk-module"]
outputs = ["./src/{file}.sml"]

[[generate]]
name = "create"
template = "module"
files = ["Generated"]

[[generate]]
name = "data"
command = ["sh", "-c", "printf fixture > data/generated/data.txt"]
outputs = ["data/generated/data.txt"]

[actions.Consumer]
deps = ["A"]
loads = ["bossLib"]
extra_inputs = ["scratch.txt", "data/generated"]
TOML
module src/Consumer.sml Consumer 'val x = Generated.x'
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$P/.holbuild"
  rm -rf "$P/data"
  rm -f "$P/src/Generated.sml"
  run "$side" "$bin" "$TMP/out/generator-and-action-inputs/$side/first" . build Consumer
  run "$side" "$bin" "$TMP/out/generator-and-action-inputs/$side/repeat" . build Consumer
done
verdict generator-and-action-inputs "$TMP/out/generator-and-action-inputs/base" "$TMP/out/generator-and-action-inputs/new"

project invalid-generator-template
cat >> "$P/holproject.toml" <<'TOML'

[generate_templates.bad]
command = "not-an-array"
TOML
compare invalid-generator-template

theory_chain() {
  project "$1" '[build]
members = ["src"]
roots = ["src/LeafScript.sml"]'
  module src/Helper.sml Helper 'val marker = true'
  write_action_theorem "$P" Stem "bool" stem "simp[]"
  cat > "$P/src/LeafScript.sml" <<'SML'
Theory Leaf
Ancestors Stem
Libs Helper

Theorem leaf:
  T
Proof
  if Helper.marker then ACCEPT_TAC StemTheory.stem else NO_TAC
QED
SML
}
theory_chain theory-chain-plain
compare theory-chain-plain . --skip-checkpoints --skip-proof-steps
compare theory-deprecated-skip-steps . --skip-checkpoints --new-ir --skip-goalfrag
theory_chain theory-chain-proof-ir
compare theory-chain-proof-ir . --skip-checkpoints
theory_chain theory-chain-with-signature
printf 'signature Helper = sig val marker : bool end\n' > "$P/src/Helper.sig"
compare theory-chain-with-signature . --skip-checkpoints

theory_spec() {
  local side=$1 bin=$2 result=$TMP/out/theory-spec/$1
  shift 2
  mkdir -p "$result"
  rm -rf "$P/.holbuild"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$P" || exit
    "$bin" -j1 --remote-cache "$remote_url" action-spec "$@" > "$result/batch" || exit
    python3 - "$result" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys

result = Path(sys.argv[1])
spec_dir = Path(".holbuild/action-specs")
for row in (result / "batch").read_text().splitlines()[1:]:
    kind, *fields = row.split()
    if kind == "action":
        key, ac_key, spec, label = fields
        data = (spec_dir / spec).read_bytes()
        assert sha256(data).hexdigest() == spec
        assert sha256(data.split(b"\naction-text\n", 1)[1]).hexdigest() == key
        assert sha256(f"holbuild-remote-ac-v1\n{key}\n".encode()).hexdigest() == ac_key
        (result / f"{label}.spec").write_bytes(data)
assert len(list(result.glob("*.spec"))) == 2
PY
  )
}

# Use both declaration sites so their staged paths and order are checked.
printf 'source input\n' > "$P/src/data.txt"
printf 'manifest input\n' > "$P/config.txt"
sed -i '/^Libs Helper$/r /dev/stdin' "$P/src/LeafScript.sml" <<'SML'
fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["data.txt"]
SML
cat >> "$P/holproject.toml" <<'TOML'

[actions.LeafTheory]
extra_inputs = ["config.txt"]
TOML

start_remote_cache_server "$TMP/theory-spec-remote" "$TMP/theory-spec-server" || exit 1
if theory_spec base "$BASE_BIN" --skip-checkpoints LeafTheory &&
   theory_spec new "$NEW_BIN" --skip-checkpoints LeafTheory; then
  verdict theory-spec "$TMP/out/theory-spec/base" "$TMP/out/theory-spec/new"
else
  failed=1
fi

warm_theory_specs() {
  (
    use_case_cache "$TMP/theory-spec-worker"
    cd "$P" || exit
    "$BASE_BIN" -j1 --remote-cache "$remote_url" action-spec --upload --skip-checkpoints LeafTheory \
      > "$TMP/theory-upload" || exit
    local digest
    while IFS= read -r digest; do
      HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES='*' "$BASE_BIN" --max-heap 768 \
        --remote-cache "$remote_url" exec-action "$digest" --cache-limit-gb 1000 \
        > "$TMP/theory-worker.log" 2>&1 || { cat "$TMP/theory-worker.log" >&2; exit 1; }
    done < <(awk '$1 == "action" {print $4}' "$TMP/theory-upload")
    "$BASE_BIN" --quiet -j1 --remote-cache "$remote_url" action-spec --skip-checkpoints LeafTheory \
      > "$TMP/theory-warm-base" || exit
    "$NEW_BIN" --quiet -j1 --remote-cache "$remote_url" action-spec --skip-checkpoints LeafTheory \
      > "$TMP/theory-warm-new" || exit
    printf 'holbuild-action-batch-v1\n' | cmp - "$TMP/theory-warm-base" &&
      diff -u "$TMP/theory-warm-base" "$TMP/theory-warm-new"
  )
}
if warm_theory_specs; then
  echo "ok          theory-spec-warm"
else
  failed=1
fi

worker_cutoff() (
  local side=$1 bin=$2 result=$TMP/out/worker-cutoff/$1
  local pass spec target server_pid=
  mkdir -p "$result"
  cp "$P/src/LeafScript.sml" "$result/LeafScript.original"
  trap 'cp "$result/LeafScript.original" "$P/src/LeafScript.sml"; cleanup_pids TERM "${server_pid:-}"' EXIT
  start_remote_cache_server "$TMP/cutoff-remote-$side" "$TMP/cutoff-server-$side" || exit
  use_case_cache "$TMP/cutoff-worker-$side"
  cd "$P" || exit
  for pass in original moved changed edited; do
    case $pass in
      original)
        write_action_theorem "$P" Stem bool stem "simp[]" ;;
      moved)
        write_action_theorem "$P" Stem bool stem "ACCEPT_TAC TRUTH"
        sed -i '/^Theorem/i (* move the proof to a different source line *)\n' src/StemScript.sml ;;
      changed)
        write_action_theorem "$P" Stem bool stem "simp[]"
        cat >> src/StemScript.sml <<'SML'
Theorem another:
  T
Proof
  simp[]
QED
SML
        ;;
      edited)
        sed -i '/then ACCEPT_TAC StemTheory.stem/s/$/ (* edit the proof *)/' src/LeafScript.sml
        rm -rf "$TMP/cutoff-worker-$side/checkpoint-store"
        ;;
    esac
    rm -rf "$P/.holbuild"
    "$BASE_BIN" -j1 --remote-cache "$remote_url" action-spec --upload LeafTheory \
      > "$result/$pass.batch" || exit
    while read -r spec target; do
      HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES='*' "$bin" --max-heap 768 \
        --remote-cache "$remote_url" exec-action "$spec" --share-deps-heap --cache-limit-gb 1000 \
        --result "$result/$pass.result" > "$result/$pass.log" 2>&1 ||
        { cat "$result/$pass.log" "$result/$pass.result" >&2; exit 1; }
      printf '%s %s %s\n' "$pass" "$target" "$(sed -n 's/^status=//p' "$result/$pass.result")"
    done < <(awk '$1 == "action" {print $4, $5}' "$result/$pass.batch")
  done > "$result/verdicts"
  require_grep 'restored shared deps-loaded heap' "$result/edited.log" || exit
  require_grep 'from: deps-loaded checkpoint' "$result/edited.log" || exit
  printf '%s\n' 'original worker-cutoff:StemTheory built' 'original worker-cutoff:LeafTheory built' \
    'moved worker-cutoff:StemTheory built' 'moved worker-cutoff:LeafTheory cached' \
    'changed worker-cutoff:StemTheory built' 'changed worker-cutoff:LeafTheory built' \
    'edited worker-cutoff:LeafTheory built' \
    | diff -u - "$result/verdicts"
)

theory_chain worker-cutoff
if worker_cutoff base "$BASE_BIN" && worker_cutoff new "$NEW_BIN"; then
  echo "ok          worker-cutoff"
else
  failed=1
fi

project run-memory-result
cat > "$P/run.sml" <<'SML'
val padding = CharVector.tabulate (65536, fn _ => #"x");
val _ = List.app (fn _ => TextIO.output (TextIO.stdErr, padding)) [(), (), ()];
val _ = TextIO.output (TextIO.stdErr, "Run out of store - interrupting threads\n");
val _ = raise Fail "nested HOL child failed";
SML
if exported=$(
  use_case_cache "$TMP/cache-base"
  cd "$P" || exit
  "$BASE_BIN" --remote-cache "$remote_url" run-action --export-only \
    --script run.sml --output result hol:boolTheory
); then
  spec=${exported##* }
  for side in base new; do
    case $side in base) bin=$BASE_BIN ;; new) bin=$NEW_BIN ;; esac
    out=$TMP/out/run-memory-result/$side
    mkdir -p "$out"
    (
      use_case_cache "$TMP/memory-$side"
      cd "$P" || exit
      HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES='*' "$bin" --remote-cache "$remote_url" \
        exec-action "$spec" --cache-limit-gb 1000 --result "$out/result" > "$out/stdout" 2> "$out/stderr"
      status=$?
      [[ $status == 2 ]] &&
        require_grep '^status=failed$' "$out/result" &&
        require_grep '^failure=memory$' "$out/result" &&
        require_grep '^memory-cause=poly-out-of-store$' "$out/result" &&
        require_grep 'Run out of store - interrupting threads' "$out/stderr" &&
        (( $(wc -c < "$out/stderr") < 70000 ))
    ) || { head -c 2048 "$out/stderr" >&2; failed=1; }
  done
else
  failed=1
fi

project overlay-input-dep
overlay_repo="$P"
write_action_theorem "$P" Writer "" writer "simp[]"
cat >> "$P/src/WriterScript.sml" <<'SML'
fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["generated/value.txt", "Generated.sml"]
fun write path text =
  let val out = TextIO.openOut path in TextIO.output (out, text); TextIO.closeOut out end
val _ = write "generated/value.txt" "generated input"
val _ = write "Generated.sml" "structure Generated = struct end"
SML
write_action_theorem "$P" Reader "" reader "simp[]"
cat >> "$P/src/ReaderScript.sml" <<'SML'
fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["generated"]
val _ = let val input = TextIO.openIn "generated/value.txt"
            val text = TextIO.inputAll input before TextIO.closeIn input
        in if text = "generated input" then () else raise Fail text end
SML
printf '\n[actions.ReaderTheory]\ndeps = ["WriterTheory"]\n' >> "$P/holproject.toml"
compare_cli theory-generated-detach --remote-cache http://127.0.0.1:9 \
  build --remote-exec http://127.0.0.1:9 --detach ReaderTheory
overlay_rev=$(init_git_repo "$overlay_repo")
project theory-dependency-input-overlay
printf '\n[dependencies.overlay-input-dep]\ngit = "%s"\nrev = "%s"\n' \
  "$overlay_repo" "$overlay_rev" >> "$P/holproject.toml"
write_action_theorem "$P" Overlay "Reader" overlay "ACCEPT_TAC ReaderTheory.reader"
compare theory-dependency-input-overlay . --skip-checkpoints OverlayTheory

theory_chain theory-chain-pipelined
replace_once "$P/src/StemScript.sml" 'simp[]' '(OS.Process.sleep (Time.fromSeconds 1); ACCEPT_TAC TRUTH)'
BUILD_JOBS=4 HOLBUILD_PIPELINE=on compare theory-chain-pipelined . --skip-checkpoints --skip-proof-steps

# Both runs use the same source and per-side cache. Each starts without outputs.
project theory-cache
write_action_theorem "$P" Cached "" cached "ACCEPT_TAC TRUTH"
compare theory-cache-publish . --skip-checkpoints
compare theory-cache-restore . --skip-checkpoints
compare theory-cache-disabled . --skip-checkpoints --no-cache
compare theory-cache-force . --skip-checkpoints --force

project remote-theory-cache
write_action_theorem "$P" Cached "" cached "ACCEPT_TAC TRUTH"
for side in base new; do
  if [[ $side == base ]]; then bin=$BASE_BIN; else bin=$NEW_BIN; fi
  start_remote_cache_server "$TMP/remote-store-$side" "$TMP/remote-stats-$side"
  rm -rf "$P/.holbuild"
  run "$side" "$bin" "$TMP/out/remote-cache-publish/$side" . \
    --remote-cache "$remote_url" build --skip-checkpoints
  rm -rf "$P/.holbuild" "$TMP/cache-$side/actions" "$TMP/cache-$side/blobs"
  run "$side" "$bin" "$TMP/out/remote-cache-restore/$side" . \
    --remote-cache "$remote_url" build --skip-checkpoints
  cleanup_pids TERM "$server_pid"
done
verdict remote-cache-publish "$TMP/out/remote-cache-publish/base" "$TMP/out/remote-cache-publish/new"
verdict remote-cache-restore "$TMP/out/remote-cache-restore/base" "$TMP/out/remote-cache-restore/new"

project project-cache-clean
for side in base new; do
  if [[ $side == base ]]; then bin=$BASE_BIN; else bin=$NEW_BIN; fi
  mkdir -p "$P/.holbuild/"{stage,logs,action-specs,run-specs}
  touch -t 200001010000 "$P/.holbuild/"{stage,logs,action-specs,run-specs}/old
  run "$side" "$bin" "$TMP/out/project-cache-clean/$side" . gc --clean-only --retention-days 1
done
verdict project-cache-clean "$TMP/out/project-cache-clean/base" "$TMP/out/project-cache-clean/new"

theory_chain theory-manifest-timeouts
cat >> "$P/holproject.toml" <<'TOML'
tactic_timeout = 4.0

[build.root_tactic_timeouts]
"src/LeafScript.sml" = 1.5

[build.theory_tactic_timeouts]
StemTheory = 0.6
TOML
compare theory-manifest-timeouts . --skip-checkpoints --no-cache
compare theory-cli-timeout-override . --skip-checkpoints --no-cache --tactic-timeout 2

theory_chain theory-check-only
compare theory-check-only . --check-only LeafTheory
compare_cli theory-check-only-hashes build --check-only --emit-output-hashes LeafTheory
compare_cli theory-check-only-repl build --check-only --repl-on-failure LeafTheory

project theory-local-operands
printf 'scratch input\n' > "$P/first.txt"
printf 'scratch again\n' > "$P/second.txt"
cat > "$P/src/OperandScript.sml" <<'SML'
Theory Operand
Ancestors bool

val SOME tools = OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR";
val true = OS.FileSys.isDir tools;
val SOME scratch = OS.Process.getEnv "HOLBUILD_SCRATCH_INPUT";
val [first, second] = String.fields (fn c => c = #":") scratch;
val true = List.all (fn file => OS.FileSys.access (file, [OS.FileSys.A_READ])) [first, second];

Theorem operand:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
compare theory-local-operands . --tool-cache operand-cache --scratch-input "$P/first.txt" --scratch-input "$P/second.txt"
compare_cli theory-local-bad-tool-cache build --tool-cache ../bad OperandTheory
compare_cli theory-local-missing-scratch build --scratch-input "$P/missing.txt" OperandTheory

project theory-static-error
write_action_theorem "$P" Fail "" fails "unknown_tactic"
compare theory-static-error . --skip-checkpoints

project theory-uncaught-exception
cat > "$P/src/FailScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fail";
val _ = print "child failure debug marker\n";
val _ = raise Fail "forced child failure";
SML
compare theory-uncaught-exception

project command-word
module src/A.sml A
module src/check.sml check
compare target-named-like-a-command . check

# Query completion without running a build or fetching HOL.
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  out="$TMP/out/complete/$side"
  mkdir -p "$out"
  (cd "$P" && "$bin" __complete build "") > "$out/stdout" 2> "$out/stderr"
  echo "exit=$?" > "$out/status"
done
verdict complete "$TMP/out/complete/base" "$TMP/out/complete/new"

# up to date: one project built in place step by step on each side.
for side in base new; do
  bin=$BASE_BIN
  if [[ $side == new ]]; then bin=$NEW_BIN; fi
  rm -rf "$TMP/projects/up-to-date"
  project up-to-date
  module src/A.sml A
  module src/B.sml B 'val y = A.x'
  step() { run "$side" "$bin" "$TMP/out/up-to-date/$side/$1" . build; }
  step 1-first
  step 2-again
  rm "$P/.holbuild/obj/src/.hol/objs/A.ui"
  step 3-without-hol-objs-ui
  rm "$P/.holbuild/obj/src/A.ui"
  step 4-without-ui
  echo junk >> "$P/.holbuild/obj/src/.hol/objs/B.uo"
  step 5-tampered-hol-objs-uo
  module src/A.sml A 'val x = 2'
  step 6-edited
  rm "$P/src/B.sml"
  step 7-removed
done
verdict up-to-date "$TMP/out/up-to-date/base" "$TMP/out/up-to-date/new"

theory_chain record-incremental
for side in base new; do
  out="$TMP/out/record-incremental/$side"
  mkdir -p "$out"
  bin=$BASE_BIN
  [[ $side == base ]] || bin=$NEW_BIN
  build_log="$out/build-log"
  original="$TMP/record-incremental-LeafScript.sml"
  cp "$P/src/LeafScript.sml" "$original"
  rm -rf "$P/.holbuild"
  (
    use_case_cache "$TMP/cache-$side"
    cd "$P" || exit
    unset HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY
    export HOLBUILD_PLAN_RECORD=check HOLBUILD_DUMP_KEYS="$out/live.keys"
    sleep 1.1
    "$bin" -j1 --verbose build LeafTheory > "$build_log" 2>&1 || exit
    cp "$HOLBUILD_DUMP_KEYS" "$out/initial.keys"
    printf '\nval _ = save_thm ("record_edit", TRUTH);\n' >> src/LeafScript.sml
    sleep 1.1
    "$bin" -j1 --verbose build LeafTheory > "$build_log" 2>&1 || exit
    grep '^holbuild: plan: from record (1 files rehashed, 1 keys changed)' "$build_log" > "$out/reuse"
    mv "$HOLBUILD_DUMP_KEYS" "$out/edited.keys"
    ! cmp -s "$out/initial.keys" "$out/edited.keys"
  )
  status=$?
  mv "$original" "$P/src/LeafScript.sml"
  if [[ $status != 0 ]]; then
    cat "$build_log"
    failed=1
  fi
  rm -f "$build_log"
done
verdict record-incremental "$TMP/out/record-incremental/base" "$TMP/out/record-incremental/new"

# Observe the action that actually reached the coordinator and ran on its
# worker. Each driver gets a cold cache and the same Python fleet and release.
fleet_run() {
  local side=$1 bin=$2 release=$3 target=${4:-hol:boolTheory} dir=$TMP/fleet-$1 result=$TMP/out/fleet/$1
  local context=$target
  if [[ $target == hol:boolTheory ]]; then context=HOL:boolTheory; fi
  mkdir -p "$result"
  if ! (cd "$P" && "$ROOT/remote-exec/local-fleet" --workers 1 --keep --dir "$dir" \
      --toolchain "$FLEET_TOOLCHAIN" --client "$bin" --coordinator "$ROOT" \
      --worker "$ROOT" --release-fixture "$release" -- \
      sh -c '
        if [ "$2" != hol:boolTheory ]; then
          mkdir -p "$1" || exit
          holbuild -j1 --max-heap 768 build --skip-checkpoints "${2#*:}" > "$1/build.log" || exit
        fi
        holbuild --max-heap 768 run-action --remote-only --remote-exec "$LOCAL_FLEET_URL" \
          --script run.sml --output result --outputs-dir "$1/outputs" "$2"
      ' sh "$dir/run" "$target") \
      > "$result/stdout" 2> "$dir.log"; then
    cat "$dir.log" >&2
    return 1
  fi
  python3 - "$dir" "$result" "$context" <<'PY'
import csv
import hashlib
from pathlib import Path
import sys

fleet, result = map(Path, sys.argv[1:3])
context = sys.argv[3]
with (fleet / "tables" / "actions.csv").open(newline="") as stream:
    (action,) = csv.DictReader(stream)
assert action["theory"] == context, action["theory"]
assert action["state"] == "done" and action["attempts"] == "1", {
    field: action[field] for field in ("state", "attempts", "last_failure")
}
key, ac_key, spec = (action[field] for field in ("input_key", "ac_key", "spec_sha256"))
text = (fleet / "remote" / "cas" / spec).read_bytes()
assert hashlib.sha256(text).hexdigest() == spec
(result / "action-keys").write_text(f"{key} {ac_key} {spec}\n")
(result / "action-spec").write_bytes(text)
outputs = fleet / "run" / "outputs" / Path(*context.split(":"))
assert (outputs / "result").read_bytes() == b"remote parity\n"
assert (outputs / "KEY").read_text().strip() == key
context_record = (outputs / "CONTEXT").read_text().strip()
assert context_record.split("@")[0] == context
(result / "context").write_text(context_record)
(result / "result").write_bytes((outputs / "result").read_bytes())
PY
}

fleet_theory() {
  local side=$1 bin=$2 release=$3 target=${4:-LeafTheory} policy=${5:-}
  local seed=${6:-}
  local dir=$TMP/fleet-theory-$1 result=$TMP/out/fleet-theory/$1
  mkdir -p "$result"
  rm -rf "$P/.holbuild"
  if ! (cd "$P" && HOLBUILD_PIPELINE=off "$ROOT/remote-exec/local-fleet" \
      --workers 1 --keep --dir "$dir" --toolchain "$FLEET_TOOLCHAIN" \
      --client "$bin" --coordinator "$ROOT" --worker "$ROOT" \
      --release-fixture "$release" -- \
      sh -c '
        target=$1
        seed=$2
        shift 2
        if [ "$seed" = client-cutoff ]; then
          env -u HOLBUILD_REMOTE_CACHE_URL holbuild -j1 --max-heap 768 build \
            --skip-checkpoints "$target" >/dev/null || exit
          sed -i "s/simp\[\]/ACCEPT_TAC TRUTH/" src/StemScript.sml || exit
        fi
        holbuild -j1 --max-heap 768 build --remote-exec "$LOCAL_FLEET_URL" \
          --remote-only --skip-checkpoints "$@" "$target"
      ' sh "$target" "$seed" ${policy:+"$policy"}) > "$dir.stdout" 2> "$dir.log"; then
    cat "$dir.stdout" "$dir.log" >&2
    return 1
  fi
  local stem extension
  local -a stems=(src/StemTheory src/LeafTheory)
  if [[ $target == useTheory ]]; then
    stems=(src/a/yTheory src/b/bTheory src/top/useTheory)
  fi
  for stem in "${stems[@]}"; do
    for extension in sig sml dat; do
      if [[ $policy == --check-only && $stem == src/LeafTheory ]]; then
        test ! -e "$P/.holbuild/obj/$stem.$extension" || return 1
      else
        test -s "$P/.holbuild/obj/$stem.$extension" || return 1
        cp "$P/.holbuild/obj/$stem.$extension" "$result/"
      fi
    done
  done
  if [[ $seed == client-cutoff ]]; then
    require_grep 'early cutoff reused 1 of 1 deferred theories' "$dir.log" || return 1
  fi
  python3 - "$dir" "$result" "$target" "$policy" "$seed" <<'PY'
import csv
import hashlib
from pathlib import Path
import sys

fleet, result = map(Path, sys.argv[1:3])
target = sys.argv[3]
check_only = sys.argv[4] == "--check-only"
with (fleet / "tables" / "actions.csv").open(newline="") as stream:
    actions = sorted(csv.DictReader(stream), key=lambda row: row["theory"])
names = [row["theory"] for row in actions]
if target == "useTheory":
    assert "order:useTheory" in names, names
elif sys.argv[5] == "client-cutoff":
    assert names == ["fleet-client-cutoff:StemTheory"], names
else:
    assert names == ["fleet-theory:LeafTheory", "fleet-theory:StemTheory"], names
rows = []
for row in actions:
    assert row["state"] == "done" and row["attempts"] == "1", {
        field: row[field] for field in ("theory", "state", "attempts", "last_failure")
    }
    label = row["theory"]
    key, ac_key, spec = (row[field] for field in ("input_key", "ac_key", "spec_sha256"))
    data = (fleet / "remote" / "cas" / spec).read_bytes()
    assert hashlib.sha256(data).hexdigest() == spec
    if check_only and label.endswith(":LeafTheory"):
        assert b"option check-only=true\n" in data
        assert not (fleet / "remote" / "ac" / ac_key).exists()
    (result / f"{label}.spec").write_bytes(data)
    rows.append(f"{label} {key} {ac_key} {spec}\n")
(result / "action-keys").write_text("".join(rows))
PY
}

fleet_prebuild() {
  local side=$1 bin=$2 dir=$TMP/fleet-prebuild-$1 result=$TMP/out/fleet-prebuild/$1
  mkdir -p "$result"
  rm -rf "$P/.holbuild"
  rm -f "$P/image.heap" "$P/program.exe"
  if ! (cd "$P" && "$ROOT/remote-exec/local-fleet" \
      --workers 1 --dir "$dir" --toolchain "$FLEET_TOOLCHAIN" \
      --client "$bin" --coordinator "$ROOT" --worker "$ROOT" \
      --release-fixture "$ROOT" -- sh -ec '
        build() {
          log=$1
          theory=$2
          shift 2
          holbuild -j1 --max-heap 768 "$@" --remote-only --remote-exec "$LOCAL_FLEET_URL" > "$log"
          grep -q "^$theory restored from cache" "$log"
        }
        build "$1/audit" StemTheory check StemTheory:stem
        build "$1/fingerprints" LeafTheory check --fingerprint LeafTheory
        build "$1/heap" ImageTheory heap image
        test -s image.heap
        build "$1/executable" ProgramTheory executable program
        test -x program.exe
        ./program.exe
      ' sh "$dir/logs") > "$result/executable" 2> "$dir.log"; then
    cat "$dir.log" "$dir/logs"/{audit,fingerprints,heap,executable} 2>/dev/null
    return 1
  fi
  grep '^StemTheory\.stem: clean (1 theorem)$' "$dir/logs/audit" > "$result/audit" &&
    grep $'^fingerprint\tLeafTheory\ttheorem\tleaf\t' "$dir/logs/fingerprints" > "$result/fingerprints" &&
    grep -qx 'hello from the executable' "$result/executable"
}

if [[ -n "$FLEET_TOOLCHAIN" ]]; then
  FLEET_TOOLCHAIN=$(realpath "$FLEET_TOOLCHAIN")
  project fleet-parity
  for side in base new; do
    case $side in base) bin=$BASE_BIN ;; new) bin=$NEW_BIN ;; esac
    out=$TMP/out/sandbox-check/$side
    HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES='*' run "$side" "$bin" "$out" . sandbox-check
    if [[ $(cat "$out/status") != exit=0 ]]; then
      echo "sandbox-check rejected the Python worker's wildcard trust configuration ($side)" >&2
      failed=1
    fi
  done
  verdict sandbox-check "$TMP/out/sandbox-check/base" "$TMP/out/sandbox-check/new"
  cat > "$P/run.sml" <<'SML'
val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR");
val out = TextIO.openOut (OS.Path.concat (dir, "result"));
val _ = (TextIO.output (out, "remote parity\n"); TextIO.closeOut out);
SML
  release=$TMP/rust-release
  mkdir -p "$release/bin"
  ln -s "$NEW_BIN" "$release/bin/holbuild"
  if fleet_run base "$BASE_BIN" "$ROOT" && fleet_run new "$NEW_BIN" "$ROOT"; then
    verdict fleet-run-action "$TMP/out/fleet/base" "$TMP/out/fleet/new"
  else
    failed=1
  fi
  if fleet_run rust-exec "$BASE_BIN" "$release"; then
    verdict fleet-exec-action "$TMP/out/fleet/base" "$TMP/out/fleet/rust-exec"
  else
    failed=1
  fi
  theory_chain fleet-theory
  if fleet_theory base "$BASE_BIN" "$ROOT" && fleet_theory new "$NEW_BIN" "$ROOT"; then
    verdict fleet-theory "$TMP/out/fleet-theory/base" "$TMP/out/fleet-theory/new"
  else
    failed=1
  fi
  if fleet_theory rust-exec "$BASE_BIN" "$release"; then
    verdict fleet-theory-exec-action "$TMP/out/fleet-theory/base" "$TMP/out/fleet-theory/rust-exec"
  else
    failed=1
  fi
  if fleet_theory check-base "$BASE_BIN" "$ROOT" LeafTheory --check-only \
     && fleet_theory check-new "$NEW_BIN" "$ROOT" LeafTheory --check-only \
     && fleet_theory check-exec "$BASE_BIN" "$release" LeafTheory --check-only; then
    verdict fleet-check-only "$TMP/out/fleet-theory/check-base" "$TMP/out/fleet-theory/check-new"
    verdict fleet-check-only-exec "$TMP/out/fleet-theory/check-base" "$TMP/out/fleet-theory/check-exec"
  else
    failed=1
  fi
  theory_chain fleet-theory
  write_action_theorem "$P" Leaf bool leaf "simp[]"
  cat >> "$P/holproject.toml" <<'TOML'

[actions.LeafTheory]
deps = ["StemTheory"]
TOML
  if fleet_theory dependency-base "$BASE_BIN" "$ROOT" \
     && fleet_theory dependency-new "$NEW_BIN" "$ROOT"; then
    verdict fleet-order-only-dependency "$TMP/out/fleet-theory/dependency-base" \
      "$TMP/out/fleet-theory/dependency-new"
  else
    failed=1
  fi
  theory_chain fleet-client-cutoff
  if fleet_theory cutoff-base "$BASE_BIN" "$ROOT" LeafTheory '' client-cutoff; then
    write_action_theorem "$P" Stem bool stem "simp[]"
    if fleet_theory cutoff-new "$NEW_BIN" "$ROOT" LeafTheory '' client-cutoff; then
      verdict fleet-client-cutoff "$TMP/out/fleet-theory/cutoff-base" "$TMP/out/fleet-theory/cutoff-new"
    else
      failed=1
    fi
  else
    failed=1
  fi
  # shellcheck source=cases/holmake-load-order/fixture.sh
  source "$ROOT/tests/cases/holmake-load-order/fixture.sh"
  write_load_order_fixture "$TMP/load-order"
  P=$TMP/load-order/project
  if fleet_theory order-base "$BASE_BIN" "$ROOT" useTheory; then
    for side in driver exec both; do
      bin=$BASE_BIN
      fixture=$ROOT
      if [[ $side != exec ]]; then bin=$NEW_BIN; fi
      if [[ $side != driver ]]; then fixture=$release; fi
      if fleet_theory "order-$side" "$bin" "$fixture" useTheory; then
        verdict "fleet-holmake-load-order-$side" "$TMP/out/fleet-theory/order-base" \
          "$TMP/out/fleet-theory/order-$side"
      else
        failed=1
      fi
    done
  else
    failed=1
  fi
  theory_chain fleet-run-project
  cat > "$P/run.sml" <<'SML'
val _ = load "LeafTheory";
val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR");
val out = TextIO.openOut (OS.Path.concat (dir, "result"));
val _ = (TextIO.output (out, "remote parity\n"); TextIO.closeOut out);
SML
  for side in base new rust-exec; do
    rm -rf "$P/.holbuild"
    case $side in
      base) bin=$BASE_BIN; fixture=$ROOT ;;
      new) bin=$NEW_BIN; fixture=$ROOT ;;
      rust-exec) bin=$BASE_BIN; fixture=$release ;;
    esac
    fleet_run "project-$side" "$bin" "$fixture" fleet-run-project:LeafTheory || failed=1
  done
  if [[ -f $TMP/out/fleet/project-base/result && -f $TMP/out/fleet/project-new/result ]]; then
    verdict fleet-project-run "$TMP/out/fleet/project-base" "$TMP/out/fleet/project-new"
  fi
  if [[ -f $TMP/out/fleet/project-base/result && -f $TMP/out/fleet/project-rust-exec/result ]]; then
    verdict fleet-project-exec "$TMP/out/fleet/project-base" "$TMP/out/fleet/project-rust-exec"
  fi

  theory_chain fleet-prebuild
  write_action_theorem "$P" Image "bool" image "simp[]"
  write_action_theorem "$P" Program "bool" program "simp[]"
  printf 'fun main () = print "hello from the executable\\n"\n' > "$P/src/Main.sml"
  cat >> "$P/holproject.toml" <<'TOML'

[[heap]]
name = "image"
output = "image.heap"
objects = ["ImageTheory"]

[[executable]]
name = "program"
output = "program.exe"
objects = ["ProgramTheory", "Main"]
TOML
  if fleet_prebuild base "$BASE_BIN" && fleet_prebuild new "$NEW_BIN"; then
    verdict fleet-command-prebuild "$TMP/out/fleet-prebuild/base" "$TMP/out/fleet-prebuild/new"
  else
    failed=1
  fi
fi

echo "refused by NEW: $refused"
exit "$failed"
