#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
(cd "$HOLBUILD_ROOT" && "${HOLBUILD_POLY:-poly}" -q --error-exit < tests/fixtures/command_summary_test.sml) \
  > "$tmpdir/summary-unit.log" 2>&1 || { cat "$tmpdir/summary-unit.log" >&2; exit 1; }
hol_rev=$(holbuild_pinned_hol_rev)
mkdir -p "$tmpdir/project/src"
cd "$tmpdir/project"
cat > holproject.toml <<TOML
[holbuild]
schema = 2
[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "$hol_rev"
[project]
name = "summary"
[build]
members = ["src"]
TOML
for name in A B C; do
  parent=
  [[ $name != B ]] || parent='open ATheory;'
  [[ $name != C ]] || parent='open BTheory;'
  cat > "src/${name}Script.sml" <<SML
open HolKernel Parse boolLib bossLib;
$parent
val _ = new_theory "$name";
val ok = store_thm("ok", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
done

build() {
  "$HOLBUILD_BIN" "$@" > "$tmpdir/build.log" 2>&1 || { cat "$tmpdir/build.log" >&2; return 1; }
}

# Exporting a plan must not turn the first build into a warm worktree.
build --remote-cache http://127.0.0.1:1 action-spec CTheory
[[ ! -e .holbuild/command-sources ]]
build build CTheory
python3 - <<'PY'
import json,pathlib
records=[json.loads(p.read_text()) for p in pathlib.Path('.holbuild/commands').glob('*.json')]
assert len(records)==1, records
assert records[0]['exit_code']==0
assert len(records[0]['plans'])==1
assert records[0]['plans'][0]['source_hashes_complete']
assert records[0]['plans'][0]['cold_worktree']
assert len(records[0]['plans'][0]['newly_observed_sources'])>=3
PY
build build CTheory
printf '\n(* root edit *)\n' >> src/AScript.sml
build build CTheory
printf '\n(* leaf edit *)\n' >> src/CScript.sml
build build CTheory
# A failed attempt advances the source baseline, so its unchanged retry is
# not reported as another source edit.
printf '\nval broken = this_is_not_declared;\n' >> src/CScript.sml
if build build CTheory; then echo 'broken script passed' >&2; exit 1; fi
if build build CTheory; then echo 'broken retry passed' >&2; exit 1; fi
python3 - <<'PY'
import json,pathlib
records=sorted((json.loads(p.read_text()) for p in pathlib.Path('.holbuild/commands').glob('*.json')),
               key=lambda r:r['started_at_ms'])
assert len(records)==6, len(records)
assert all(r['ended_at_ms']>=r['started_at_ms'] for r in records)
assert not records[1]['plans'][0]['changed_sources']
assert records[1]['local_outcomes']['built']==0
root=records[2]['plans'][0]['changed_sources']
assert len(root)==1 and root[0]['name']=='ATheory', root
assert root[0]['affected_theories_in_plan']==3, root
leaf=records[3]['plans'][0]['changed_sources']
assert len(leaf)==1 and leaf[0]['name']=='CTheory', leaf
assert leaf[0]['affected_theories_in_plan']==1
assert records[4]['exit_code']==1 and records[5]['exit_code']==1
assert records[4]['plans'][0]['changed_sources']
assert not records[5]['plans'][0]['changed_sources']
# Failed attempts record what failed, and when.
assert records[3]['failures']==[] and 'first_failure_at_ms' not in records[3], records[3]
for r in records[4:]:
    assert [f['theory'] for f in r['failures']]==['CTheory'] and 'this_is_not_declared' in r['failures'][0]['error'], r['failures']
    assert r['started_at_ms']<=r['first_failure_at_ms']<=r['ended_at_ms'], r
PY

# The CLI treats a closed non-JSON output pipe as success; its record must agree.
python3 - "$HOLBUILD_BIN" "$tmpdir/broken-pipe.json" <<'PY'
import json,os,pathlib,subprocess,sys
env=dict(os.environ, HOLBUILD_COMMAND_RECORD=sys.argv[2])
binary=os.environ.get('REAL_HOLBUILD_BIN', sys.argv[1])
with subprocess.Popen(['/bin/sh','-c','export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"','sh',
                       binary,'build','BTheory'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, restore_signals=False) as p:
    p.stdout.close()
    code=p.wait(timeout=60)
    error=p.stderr.read().decode()
record=json.loads(pathlib.Path(sys.argv[2]).read_text())
assert code==0 and record['exit_code']==code, (code, record, error)
PY

# Caller-owned summaries are per process, and do not enter the plan key.
HOLBUILD_COMMAND_RECORD="$tmpdir/not-this-process.json" HOLBUILD_COMMAND_RECORD_PID=not-a-pid \
  build --version
[[ ! -e "$tmpdir/not-this-process.json" ]]

# A theory's generated sources belong to the attempt which built their owner.
mkdir -p "$tmpdir/generated/src"
cd "$tmpdir/generated"
cat > holproject.toml <<TOML
[holbuild]
schema = 2
[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "$hol_rev"
[project]
name = "summary_generated"
[build]
members = ["src"]
[actions.UseLib]
deps = ["GenTheory"]
TOML
cat > src/GenScript.sml <<'SML'
Theory Gen
Ancestors bool
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["GenML.sml"];
val () = let val out = TextIO.openOut "GenML.sml"
         in TextIO.output (out, "structure GenML = struct val x = 42 end\n"); TextIO.closeOut out end;
SML
cat > src/UseLib.sml <<'SML'
structure UseLib = struct val y = GenML.x + 1 end
SML
build build UseLib
build build UseLib
sed -i 's/x = 42/x = 43/' src/GenScript.sml
build build UseLib
build build UseLib
python3 - <<'PYCODE'
import hashlib,json,pathlib
records=sorted((json.loads(p.read_text()) for p in pathlib.Path('.holbuild/commands').glob('*.json')),
               key=lambda r:r['started_at_ms'])
assert len(records)==4, records
assert all(len(r['plans'])==1 for r in records), records
first=records[0]['plans'][0]
assert any(s['path']=='src/GenML.sml' for s in first['newly_observed_sources']), first
for i in (1,3):
    plan=records[i]['plans'][0]
    assert not plan['changed_sources'] and not plan['newly_observed_sources'], plan
changed=records[2]['plans'][0]['changed_sources']
generated=next(s for s in changed if s['path']=='src/GenML.sml')
assert generated['sha256']==hashlib.sha256(pathlib.Path('src/GenML.sml').read_bytes()).hexdigest(), changed
PYCODE
