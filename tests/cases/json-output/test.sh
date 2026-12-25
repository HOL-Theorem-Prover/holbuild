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
write_simple_project "$project" json-output

cat > "$project/src/JScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "J";
Theorem j_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = export_theory();
SML

json_stdout=$tmpdir/json.stdout
json_stderr=$tmpdir/json.stderr
(cd "$project" && "$HOLBUILD_BIN" --json build JTheory) > "$json_stdout" 2> "$json_stderr"
require_file "$project/.holbuild/obj/src/JTheory.dat"
if [[ -s "$json_stderr" ]]; then
  echo "json mode wrote to stderr" >&2
  cat "$json_stderr" >&2
  exit 1
fi

python3 - "$json_stdout" "$project/src/JScript.sml" <<'PY'
import json
import sys
from pathlib import Path

path = sys.argv[1]
lines = [line.rstrip('\n') for line in open(path, encoding='utf-8') if line.strip()]
if not lines:
    raise SystemExit('no json output')
events = []
for line in lines:
    if not line.startswith('{'):
        raise SystemExit(f'non-json output: {line!r}')
    events.append(json.loads(line))
if not any(e.get('event') == 'node_finished' and e.get('target') == 'JTheory' and e.get('outcome') == 'built' for e in events):
    raise SystemExit('missing JTheory built node_finished event')
started = [e for e in events if e.get('event') == 'node_started' and e.get('target') == 'JTheory']
finished = [e for e in events if e.get('event') == 'node_finished' and e.get('target') == 'JTheory']
if not started or not finished or started[-1].get('key') != finished[-1].get('key'):
    raise SystemExit('node start/finish keys do not correlate')
for event in started + finished:
    key = event.get('key', '')
    if '\x00' in key or '\\u0000' in key:
        raise SystemExit(f'node key exposes internal NUL-delimited action key: {key!r}')
    if not key.startswith(event.get('target', '') + '#'):
        raise SystemExit(f'node key does not include display target: {key!r}')
    if event.get('package') != 'json-output' or event.get('source') != 'src/JScript.sml':
        raise SystemExit(f'node event lost source metadata: {event!r}')
    if event['source_path'] != str(Path(sys.argv[2]).resolve()):
        raise SystemExit(f'node event reported the wrong source path: {event!r}')
if not any(e.get('event') == 'build_finished' and isinstance(e.get('elapsed_ms'), int) for e in events):
    raise SystemExit('missing build_finished elapsed event')
if any(e["event"] == "build_attempt" for e in events):
    raise SystemExit('a plain theory build reported a speculative attempt')
if any('\\u0000' in line or '\x1b' in line or '\r' in line for line in lines):
    raise SystemExit('internal keys or status redraw escaped into json output')
PY

if grep -q "JTheory built" "$json_stdout"; then
  echo "plain status output escaped into json mode" >&2
  exit 1
fi

cat > "$project/src/BadDefinitionScript.sml" <<'SML'
Theory BadDefinition
Ancestors arithmetic

val _ = print "Uncaught exception in earlier output";
val _ =
  let val render = !Feedback.ERR_to_string
  in Feedback.ERR_to_string := fn error =>
       let val header = "while checking the definition:\n" ^ render error ^
             "\ntactic timed out in diagnostic text\ntheorem: unrelated (line 99)\nsource: unrelated.sml:99\n"
           (* Put the first byte of a multibyte character across the excerpt limit. *)
           val padding = String.implode (List.tabulate (65535 - String.size header, fn _ => #"x"))
       in header ^ padding ^ "\226\128\166\n" ^
          String.concat (List.tabulate (100, fn _ => "continued diagnostic\n")) ^
          "BadDefinitionScript.sml:19:20: parse error: in diagnostic text\n"
       end
  end;

val _ = OS.FileSys.chDir ".hol";
Definition malformed_def:
  malformed (n:num) = < n
End
SML
cat > "$project/src/KilledScript.sml" <<'SML'
Theory Killed
Ancestors bool

val _ =
  (Feedback.output_ERR (Feedback.exn_to_string (mk_HOL_ERR "Optional" "branch" "handled diagnostic"));
   Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill));
SML
cat > "$project/src/LaterExceptionScript.sml" <<'SML'
Theory LaterException
Ancestors bool

val _ = ((raise mk_HOL_ERR "Optional" "branch" "handled diagnostic")
         handle e as HOL_ERR _ => print (Feedback.exn_to_string e));
SML
cat >> "$project/src/LaterExceptionScript.sml" <<'SML'
val _ = print (String.concat (List.tabulate (100, fn _ => "ordinary output\n")));
val _ = raise Fail "terminal Basis exception";
SML
sed -e 's/^Theory LaterException$/Theory NativeException/' \
  -e '$d' "$project/src/LaterExceptionScript.sml" > "$project/src/NativeExceptionScript.sml"
cat >> "$project/src/NativeExceptionScript.sml" <<'SML'
val _ = TextIO.flushOut TextIO.stdOut;
val _ =
  if OS.Process.isSuccess (OS.Process.system
    "printf '%s\\n' 'val _ = raise Fail \"terminal Basis exception\";' | poly -q --error-exit")
  then raise Fail "expected Poly/ML to fail"
  else OS.Process.exit OS.Process.failure;
SML

cat > "$project/src/PlainExitScript.sml" <<'SML'
Theory PlainExit
Ancestors bool

val _ =
  (print (Feedback.exn_to_string (mk_HOL_ERR "Optional" "branch" "handled diagnostic"));
   print (String.concat (List.tabulate (100, fn _ => "ordinary output\n")));
   print "leaving with a failure status\n";
   OS.Process.exit OS.Process.failure);
SML
cat > "$project/src/SinkThenExitScript.sml" <<'SML'
Theory SinkThenExit
Ancestors bool

val _ =
  (Feedback.output_ERR (Feedback.exn_to_string (mk_HOL_ERR "Optional" "branch" "handled diagnostic"));
   print "holbuild check failed, exiting\n";
   TextIO.flushOut TextIO.stdOut;
   OS.Process.exit OS.Process.failure);
SML
sed -e 's/^Theory SinkThenExit$/Theory PartialTimingExit/' \
  -e 's/holbuild check failed, exiting/holbuild hol-phases srclib=7/' \
  "$project/src/SinkThenExitScript.sml" > "$project/src/PartialTimingExitScript.sml"
sed -e 's/^Theory SinkThenExit$/Theory ShortPhaseExit/' \
  -e 's/holbuild check failed, exiting/holbuild hol-phases holpartend=7 holexitmark=8/' \
  "$project/src/SinkThenExitScript.sml" > "$project/src/ShortPhaseExitScript.sml"
cat > "$project/src/SinkThenSilentExitScript.sml" <<'SML'
Theory SinkThenSilentExit
Ancestors bool

val _ =
  (Feedback.output_ERR (Feedback.exn_to_string (mk_HOL_ERR "Optional" "branch" "handled diagnostic"));
   OS.FileSys.chDir ".hol");
val _ = OS.Process.exit OS.Process.failure;
SML

for theory in BadDefinition Killed LaterException NativeException PlainExit SinkThenExit PartialTimingExit ShortPhaseExit SinkThenSilentExit; do
  if (cd "$project" && "$HOLBUILD_BIN" --json build "${theory}Theory") > "$tmpdir/$theory.jsonl"; then
    echo "expected ${theory}Theory build to fail" >&2
    exit 1
  fi
done
if (cd "$project" && "$HOLBUILD_BIN" --json build BadDefinitionTheory ShortPhaseExitTheory) > "$tmpdir/combined.jsonl"; then
  echo "expected both theory builds to fail" >&2
  exit 1
fi

python3 - "$tmpdir/BadDefinition.jsonl" "$tmpdir/Killed.jsonl" \
  "$tmpdir/LaterException.jsonl" "$tmpdir/NativeException.jsonl" \
  "$tmpdir/PlainExit.jsonl" "$tmpdir/SinkThenExit.jsonl" "$tmpdir/PartialTimingExit.jsonl" "$tmpdir/ShortPhaseExit.jsonl" \
  "$tmpdir/SinkThenSilentExit.jsonl" "$tmpdir/combined.jsonl" <<'PY'
import json
import sys
from pathlib import Path

def failure_events(path):
    events = [json.loads(line) for line in Path(path).read_text().splitlines()]
    node, = [e for e in events if e['event'] == 'node_failed']
    error, = [e for e in events if e['event'] == 'error']
    return node, error

node, error = failure_events(sys.argv[1])
assert node['target'] == 'BadDefinitionTheory', node
assert node['failure']['source_file'] == 'src/BadDefinitionScript.sml', node
assert node['failure']['kind'] == error['failure']['kind'] == 'child_failure', (node, error)
assert error['failure']['source_file'] == node['failure']['source_file'], error
for event in (node, error):
    assert 'theorem' not in event['failure'] and 'source_line' not in event['failure'], event
assert 'child failure:\nException raised at TotalDefn.xDefine:' in error['message'], error
assert "Don't expect to find a <" in error['message'], error
assert 'tactic timed out in diagnostic text' in error['message'], error
assert 'source: unrelated.sml:99' in error['message'], error
assert "\ufffd" not in error['message'], error

node, error = failure_events(sys.argv[2])
assert node['target'] == 'KilledTheory', node
assert node['failure']['kind'] == error['failure']['kind'] == 'unknown', (node, error)
assert 'HOL was killed by signal' in error['message'], error
assert 'Exception raised at Optional.branch:' in error['message'], error

node, error = failure_events(sys.argv[3])
assert node['target'] == 'LaterExceptionTheory', node
assert 'terminal Basis exception' in error['message'], error
assert 'handled diagnostic' not in error['message'], error

node, error = failure_events(sys.argv[4])
assert node['target'] == 'NativeExceptionTheory', node
assert node['failure']['kind'] == error['failure']['kind'] == 'unknown', (node, error)
assert 'Exception- Fail "terminal Basis exception" raised' in error['message'], error
assert 'handled diagnostic' not in error['message'], error

exit_reasons = ('leaving with a failure status', 'holbuild check failed, exiting',
                'holbuild hol-phases srclib=7', 'holbuild hol-phases holpartend=7 holexitmark=8')
for path, reason in zip(sys.argv[5:9], exit_reasons):
    node, error = failure_events(path)
    assert node['failure']['kind'] == error['failure']['kind'] == 'unknown', (node, error)
    assert reason in error['message'], error

node, error = failure_events(sys.argv[9])
assert node['failure']['kind'] == error['failure']['kind'] == 'unknown', (node, error)

combined = [json.loads(line) for line in Path(sys.argv[10]).read_text().splitlines()]
assert {e['target']: e['failure']['kind'] for e in combined if e['event'] == 'node_failed'} == {
    'BadDefinitionTheory': 'child_failure', 'ShortPhaseExitTheory': 'unknown'
}, combined
error, = [e for e in combined if e['event'] == 'error']
assert error['failure']['kind'] == 'child_failure', error
assert 'tactic timed out in diagnostic text' in error['message'], error
PY

check_source_path() {
  python3 - "$@" <<'PY'
import json
import sys
from pathlib import Path

log, target, package, relative, physical, *outcome = sys.argv[1:]
events = [json.loads(line) for line in Path(log).read_text().splitlines()]
expected = str(Path(physical).resolve())
selected = [event for event in events
            if event.get('target') == target and event['event'] in ('node_started', 'node_finished')]
assert selected and selected[-1]['event'] == 'node_finished', (target, events)
assert any(event['event'] == 'node_started' for event in selected), selected
assert all((event['package'], event['source'], event['source_path']) == (package, relative, expected)
           for event in selected), selected
if outcome:
    assert selected[-1]['outcome'] == outcome[0], selected[-1]
PY
}

(cd "$project" && "$HOLBUILD_BIN" --json build JTheory) > "$tmpdir/current.json"
check_source_path "$tmpdir/current.json" JTheory json-output src/JScript.sml "$project/src/JScript.sml" "is up to date"
rm -rf "$project/.holbuild"
(cd "$project" && "$HOLBUILD_BIN" --json build JTheory) > "$tmpdir/cached.json"
check_source_path "$tmpdir/cached.json" JTheory json-output src/JScript.sml "$project/src/JScript.sml" "restored from cache"

dep=$tmpdir/dependency
write_simple_project "$dep" dep
cat >> "$project/holproject.toml" <<'TOML'

[dependencies.dep]
git = "https://example.invalid/dep.git"
rev = "1111111111111111111111111111111111111111"

[[generate]]
name = "generate-script"
command = ["cp", "Generated.in", "src/GeneratedScript.sml"]
inputs = ["Generated.in"]
outputs = ["src/GeneratedScript.sml"]
TOML
cat > "$project/.holconfig.toml" <<'TOML'
[overrides.dep]
path = "../dependency"
TOML
write_action_theorem "$project" Generated bool generated_truth 'ACCEPT_TAC TRUTH'
mv "$project/src/GeneratedScript.sml" "$project/Generated.in"
write_action_theorem "$dep" Shadow bool tree_truth 'ACCEPT_TAC TRUTH'

write_owner() {
  cat > "$dep/src/OwnerScript.sml" <<SML
Theory Owner
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["$1"];
val () = let val out = TextIO.openOut "$1"
         in TextIO.output (out, "$2"); TextIO.closeOut out end;
SML
}
write_owner ShadowScript.sml 'Theory Shadow\nAncestors bool\nTheorem overlay_truth: T\nProof ACCEPT_TAC TRUTH\nQED\n'
(cd "$project" && "$HOLBUILD_BIN" --json build OwnerTheory ShadowTheory GeneratedTheory) > "$tmpdir/admitted.json" ||
  { cat "$tmpdir/admitted.json" >&2; exit 1; }
overlay="$project/.holbuild/packages/dep/extra-outputs/src/ShadowScript.sml"
require_file "$overlay"
check_source_path "$tmpdir/admitted.json" OwnerTheory dep src/OwnerScript.sml "$dep/src/OwnerScript.sml"
check_source_path "$tmpdir/admitted.json" ShadowTheory dep src/ShadowScript.sml "$overlay"
check_source_path "$tmpdir/admitted.json" GeneratedTheory json-output src/GeneratedScript.sml "$project/src/GeneratedScript.sml"

write_owner Other.sml 'structure Other = struct end\n'
(cd "$project" && "$HOLBUILD_BIN" --json build OwnerTheory ShadowTheory) > "$tmpdir/unadmitted.json" ||
  { cat "$tmpdir/unadmitted.json" >&2; exit 1; }
check_source_path "$tmpdir/unadmitted.json" ShadowTheory dep src/ShadowScript.sml "$dep/src/ShadowScript.sml"

bad_project=$tmpdir/bad-project
mkdir -p "$bad_project/src"
write_simple_project "$bad_project" json-output
python3 - <<PY
from pathlib import Path
long_goal = "p" * 5000
Path("$bad_project/src/BadScript.sml").write_text(fr'''open HolKernel Parse boolLib bossLib;
val _ = new_theory "Bad";
val _ = ((raise mk_HOL_ERR "Optional" "branch" "handled diagnostic")
         handle e as HOL_ERR _ => print (Feedback.exn_to_string e));
Theorem continued:
  T
Proof
  ACCEPT_TAC TRUTH
QED
val _ = print (String.concat (List.tabulate (16, fn _ => "continued output\\n")));
Theorem bad_thm:
  {long_goal}
Proof
  FAIL_TAC "json failure"
QED
val _ = export_theory();
''')
PY

write_action_theorem "$bad_project" Blocked Bad blocked_truth 'ACCEPT_TAC TRUTH'
fail_stdout=$tmpdir/fail.stdout
fail_stderr=$tmpdir/fail.stderr
if (cd "$bad_project" && "$HOLBUILD_BIN" --json build BlockedTheory) > "$fail_stdout" 2> "$fail_stderr"; then
  echo "expected json failure build to fail" >&2
  exit 1
fi
if [[ -s "$fail_stderr" ]]; then
  echo "json failure mode wrote to stderr" >&2
  cat "$fail_stderr" >&2
  exit 1
fi

python3 - "$fail_stdout" "$bad_project" <<'PY'
import json
import sys
from pathlib import Path

path = sys.argv[1]
project = Path(sys.argv[2])
events = []
for line in open(path, encoding='utf-8'):
    line = line.rstrip('\n')
    if not line:
        continue
    if not line.startswith('{'):
        raise SystemExit(f'non-json failure output: {line!r}')
    events.append(json.loads(line))
if any('log' in event or 'debug_artifacts' in event for event in events):
    raise SystemExit(f'json mode should not expose retained debug artifact paths: {events!r}')
errors = [e for e in events if e.get('event') == 'error']
if not errors:
    raise SystemExit('missing structured error event')
message = '\n'.join(e.get('message', '') for e in errors)
if 'failed tactic top input goal:' not in message:
    raise SystemExit('structured error did not include top-goal context')
if 'json failure' not in message:
    raise SystemExit('structured error lost failure detail')
child = message.split('child failure:\n', 1)[1]
if not child.startswith('Exception raised at boolLib.store_thm_at:') or 'handled diagnostic' in child:
    raise SystemExit(f'structured error selected a handled diagnostic: {child!r}')
if 'instrumented log:' in message or 'child log:' in message:
    raise SystemExit(f'structured error exposed a log path: {message!r}')
failed = [e for e in events if e.get('event') == 'node_failed' and e.get('target') == 'BadTheory']
if not failed:
    raise SystemExit('missing node_failed event')
skipped, = [event for event in events if event['event'] == 'node_skipped']
assert skipped['target'] == 'BlockedTheory', skipped
assert skipped['source_path'] == str((project / 'src/BlockedScript.sml').resolve()), skipped
for event in failed:
    if event.get('package') != 'json-output' or event.get('source') != 'src/BadScript.sml':
        raise SystemExit(f'node_failed lost source metadata: {event!r}')
    if event['source_path'] != str((project / 'src/BadScript.sml').resolve()):
        raise SystemExit(f'node_failed reported the wrong source path: {event!r}')
    if '\x00' in event.get('key', '') or '\\u0000' in event.get('key', ''):
        raise SystemExit(f'node_failed key exposes internal NUL key: {event!r}')
    failure = event.get('failure')
    if not isinstance(failure, dict):
        raise SystemExit(f'node_failed missing failure object: {event!r}')
    if failure.get('kind') != 'proof_failure':
        raise SystemExit(f'unexpected failure kind: {failure!r}')
    if failure.get('theorem') != 'bad_thm':
        raise SystemExit(f'failure lost theorem name: {failure!r}')
    if failure.get('source_file') != 'src/BadScript.sml' or not isinstance(failure.get('source_line'), int):
        raise SystemExit(f'failure lost source location: {failure!r}')
    if 'FAIL_TAC "json failure"' not in failure.get('plan_position', ''):
        raise SystemExit(f'failure lost plan position: {failure!r}')
    if failure.get('input_goal_count') != 1:
        raise SystemExit(f'failure lost input goal count: {failure!r}')
    if failure.get('top_goal_truncated') is not True:
        raise SystemExit(f'failure did not report top-goal truncation: {failure!r}')
    if failure.get('top_goal_preview_bytes') != 4096 or failure.get('evidence_mode') != 'preview_only':
        raise SystemExit(f'failure lost bounded evidence metadata: {failure!r}')
for subdir in ['logs', 'stage']:
    root = project / '.holbuild' / subdir
    if root.exists() and any(root.rglob('*')):
        raise SystemExit(f'json mode left stateful {subdir} files under {root}')
PY

retain_stdout=$tmpdir/retain.stdout
retain_stderr=$tmpdir/retain.stderr
if (cd "$bad_project" && "$HOLBUILD_BIN" --json build --retain-debug-artifacts BadTheory) > "$retain_stdout" 2> "$retain_stderr"; then
  echo "expected retained json failure build to fail" >&2
  exit 1
fi
if [[ -s "$retain_stderr" ]]; then
  echo "retained json failure mode wrote to stderr" >&2
  cat "$retain_stderr" >&2
  exit 1
fi

python3 - "$retain_stdout" "$bad_project" <<'PY'
import json
import sys
from pathlib import Path

path = sys.argv[1]
project = Path(sys.argv[2])
events = [json.loads(line) for line in open(path, encoding='utf-8') if line.strip()]
if any('log' in event for event in events):
    raise SystemExit(f'retained json should not restore top-level log fields: {events!r}')
failed = [e for e in events if e.get('event') == 'node_failed' and e.get('target') == 'BadTheory']
errors = [e for e in events if e.get('event') == 'error']
if not failed or not errors:
    raise SystemExit(f'missing retained failure/error events: {events!r}')
for event in failed + errors:
    artifacts = event.get('debug_artifacts')
    if not isinstance(artifacts, dict) or not artifacts.get('log'):
        raise SystemExit(f'retained failure missing debug_artifacts.log: {event!r}')
    log = project / artifacts['log'] if not Path(artifacts['log']).is_absolute() else Path(artifacts['log'])
    if not log.is_file():
        raise SystemExit(f'debug_artifacts.log does not exist: {log}')
    text = log.read_text(encoding='utf-8', errors='replace')
    if 'json failure' not in text or 'p' * 5000 not in text:
        raise SystemExit('retained debug log lost full failure context')
message = '\n'.join(e.get('message', '') for e in errors)
if 'instrumented log:' in message or 'child log:' in message:
    raise SystemExit(f'retained json message exposed legacy log text: {message!r}')
stage = project / '.holbuild' / 'stage'
if stage.exists() and any(stage.rglob('*')):
    raise SystemExit(f'retained debug artifacts should not retain stage files under {stage}')
PY

trace_stdout=$tmpdir/trace.stdout
trace_stderr=$tmpdir/trace.stderr
if (cd "$project" && "$HOLBUILD_BIN" --json build --trace-steps JTheory) > "$trace_stdout" 2> "$trace_stderr"; then
  echo "expected json trace-steps stub to reject --trace-steps" >&2
  exit 1
fi
if [[ -s "$trace_stderr" ]]; then
  echo "json trace rejection wrote to stderr" >&2
  cat "$trace_stderr" >&2
  exit 1
fi
python3 - "$trace_stdout" <<'PY'
import json
import sys

events = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8') if line.strip()]
message = '\n'.join(e.get('message', '') for e in events if e.get('event') == 'error')
if 'structured proof-step trace events' not in message:
    raise SystemExit(f'json trace rejection did not explain proof-step trace stub: {message!r}')
PY

gen_fail_project=$tmpdir/gen-fail-project
mkdir -p "$gen_fail_project"
cat > "$gen_fail_project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "json-generator-failure"

[build]
members = ["gen"]

[[generate]]
name = "bad-gen"
command = ["python3", "-c", "import sys; print('generator boom'); sys.exit(7)"]
outputs = ["gen/BadScript.sml"]
TOML

gen_fail_stdout=$tmpdir/gen-fail.stdout
gen_fail_stderr=$tmpdir/gen-fail.stderr
if (cd "$gen_fail_project" && "$HOLBUILD_BIN" --json build BadTheory) > "$gen_fail_stdout" 2> "$gen_fail_stderr"; then
  echo "expected json generator failure to fail" >&2
  exit 1
fi
if [[ -s "$gen_fail_stderr" ]]; then
  echo "json generator failure wrote to stderr" >&2
  cat "$gen_fail_stderr" >&2
  exit 1
fi

python3 - "$gen_fail_stdout" "$gen_fail_project" <<'PY'
import json
import sys
from pathlib import Path

path = sys.argv[1]
project = Path(sys.argv[2])
events = []
for line in open(path, encoding='utf-8'):
    line = line.rstrip('\n')
    if not line:
        continue
    if not line.startswith('{'):
        raise SystemExit(f'non-json generator failure output: {line!r}')
    events.append(json.loads(line))
if any('log' in event or 'debug_artifacts' in event for event in events):
    raise SystemExit(f'json generator failure exposed a debug artifact path: {events!r}')
message = '\n'.join(e.get('message', '') for e in events if e.get('event') == 'error')
if 'generator bad-gen failed' not in message or 'generator boom' not in message:
    raise SystemExit(f'json generator failure lost message/output: {message!r}')
if '.log' in message or 'log:' in message:
    raise SystemExit(f'json generator failure exposed log text/path: {message!r}')
holbuild = project / '.holbuild'
if holbuild.exists() and any(holbuild.rglob('*.log')):
    raise SystemExit(f'json generator failure left log files under {holbuild}')
PY

gen_retain_stdout=$tmpdir/gen-retain.stdout
gen_retain_stderr=$tmpdir/gen-retain.stderr
if (cd "$gen_fail_project" && "$HOLBUILD_BIN" --json build --retain-debug-artifacts BadTheory) > "$gen_retain_stdout" 2> "$gen_retain_stderr"; then
  echo "expected retained json generator failure to fail" >&2
  exit 1
fi
if [[ -s "$gen_retain_stderr" ]]; then
  echo "retained json generator failure wrote to stderr" >&2
  cat "$gen_retain_stderr" >&2
  exit 1
fi

python3 - "$gen_retain_stdout" "$gen_fail_project" <<'PY'
import json
import sys
from pathlib import Path

path = sys.argv[1]
project = Path(sys.argv[2])
events = [json.loads(line) for line in open(path, encoding='utf-8') if line.strip()]
errors = [e for e in events if e.get('event') == 'error']
if not errors:
    raise SystemExit(f'missing retained generator error event: {events!r}')
for event in errors:
    if 'log' in event:
        raise SystemExit(f'retained generator error restored top-level log: {event!r}')
    artifacts = event.get('debug_artifacts')
    if not isinstance(artifacts, dict) or not artifacts.get('log'):
        raise SystemExit(f'retained generator error missing debug_artifacts.log: {event!r}')
    log = project / artifacts['log'] if not Path(artifacts['log']).is_absolute() else Path(artifacts['log'])
    if not log.is_file():
        raise SystemExit(f'generator debug_artifacts.log does not exist: {log}')
    text = log.read_text(encoding='utf-8', errors='replace')
    if 'generator boom' not in text:
        raise SystemExit(f'generator debug log lost output: {text!r}')
message = '\n'.join(e.get('message', '') for e in errors)
if 'generator bad-gen failed' not in message or 'generator boom' not in message:
    raise SystemExit(f'retained generator failure lost bounded message/output: {message!r}')
PY

# Close the reader after a worker starts, so its next status write sees EPIPE.
python3 - "$HOLBUILD_BIN" "$project" <<'PYTHON'
import json
import os
import signal
import subprocess
import sys
import tempfile

with tempfile.TemporaryFile() as errors:
    process = subprocess.Popen(
        [sys.argv[1], '--json', '-j2', 'build', '--force', 'JTheory'],
        cwd=sys.argv[2], stdout=subprocess.PIPE, stderr=errors,
        start_new_session=True,
    )
    try:
        for line in process.stdout:
            event = json.loads(line)
            if event.get('event') == 'node_started' and event.get('target') == 'JTheory':
                break
        else:
            raise SystemExit('worker never started before stdout closed')
        process.stdout.close()
        try:
            status = process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            raise SystemExit('parallel build hung after its JSON reader closed stdout')
        if status == 0:
            raise SystemExit('closed JSON stdout should fail the build')
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
PYTHON

# An earlier handled diagnostic must not replace the final uncaught failure.
cp "$HOLBUILD_ROOT/tests/fixtures/TerminalFailureScript.sml" "$project/src/TerminalFailureScript.sml"
if (cd "$project" && "$HOLBUILD_BIN" --json build --skip-checkpoints TerminalFailureTheory) \
    > "$tmpdir/terminal.stdout" 2> "$tmpdir/terminal.stderr"; then
  echo "expected terminal exception build to fail" >&2
  exit 1
fi
if [[ -s "$tmpdir/terminal.stderr" ]]; then
  cat "$tmpdir/terminal.stderr" >&2
  exit 1
fi
python3 - "$tmpdir/terminal.stdout" <<'PY'
import json
import sys
from pathlib import Path

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines() if line.strip()]
failure = next(e for e in events if e.get('event') == 'node_failed')
assert failure['target'] == 'TerminalFailureTheory' and failure['failure']['kind'] == 'child_failure', failure
message = next(e['message'] for e in events if e.get('event') == 'error')
summary = message.split('child failure:\n', 1)[1]
assert summary.startswith('Uncaught exception'), summary
assert 'terminal child failure' in summary.splitlines()[0], summary
assert 'preceding HOL output:' in summary and 'HOL message: terminal context' in summary, summary
assert 'handled diagnostic' not in summary, summary
assert len(summary.strip().splitlines()) <= 12, summary
PY

cp "$HOLBUILD_ROOT/tests/fixtures/UnterminatedOutputScript.sml" "$project/src/UnterminatedOutputScript.sml"
for option in --skip-checkpoints --probes-may-follow; do
  status=0
  (cd "$project" && "$HOLBUILD_BIN" --json build "$option" UnterminatedOutputTheory) \
    > "$tmpdir/unterminated.jsonl" 2> "$tmpdir/unterminated.stderr" || status=$?
  [[ $status -eq 1 ]] || { echo "$option: expected exit 1, got $status" >&2; exit 1; }
  python3 - "$tmpdir/unterminated.jsonl" <<'PY'
import json
import sys
from pathlib import Path

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
failure = next(e for e in events if e['event'] == 'node_failed')
assert failure['target'] == 'UnterminatedOutputTheory', failure
assert failure['failure']['kind'] == 'child_failure', failure
message = next(e['message'] for e in events if e['event'] == 'error')
assert '\nUncaught exception at UnterminatedOutputScript.sml:4:' in message, message
assert '\nunterminated output\n' in message, message
PY
done

# A statement that HOL's term type checker rejects is a type error, not an opaque child failure.
cat > "$project/src/StatementTypeErrorScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "StatementTypeError";
Theorem already_checked:
  T
Proof
  simp[]
QED

Theorem
  (* The name follows the keyword (* and a nested comment *). *)
  ill_typed:
  (0:num) = T
Proof
  simp[]
QED

Theorem later:
  T
Proof
  simp[]
QED
val _ = export_theory();
SML

check_statement_type_error() {
  local name=$1
  shift
  if (cd "$project" && "$HOLBUILD_BIN" --json build StatementTypeErrorTheory) \
      > "$tmpdir/$name.stdout" 2> "$tmpdir/$name.stderr"; then
    echo "expected $name build to fail" >&2
    exit 1
  fi
  python3 - "$tmpdir/$name.stdout" "$@" <<'PY'
import json
import sys
from pathlib import Path

log, *location = sys.argv[1:]
events = [json.loads(line) for line in Path(log).read_text().splitlines() if line.strip()]
event, = [e for e in events if e['event'] == 'node_failed']
failure = event['failure']
assert event['target'] == 'StatementTypeErrorTheory' and failure['kind'] == 'type_error', event
message, = [e['message'] for e in events if e['event'] == 'error']
assert 'Q.store_thm_at' in message and 'Preterm.type-analysis' in message, message
if len(location) == 2:
    theorem, line = location
    assert (failure.get('theorem'), failure.get('source_line')) == (theorem, int(line)), message
else:
    expected_location, = location
    assert expected_location in message, message
    assert 'theorem' not in failure and 'source_line' not in failure, event
PY
}

check_statement_type_error statement-type ill_typed 9

# Term parser locations also survive a plain build.
sed -i 's|(0:num) = T|T /\\|' "$project/src/StatementTypeErrorScript.sml"
if (cd "$project" && "$HOLBUILD_BIN" build --skip-checkpoints --skip-proof-steps StatementTypeErrorTheory) \
    > "$tmpdir/statement-parse.log" 2>&1; then
  echo "expected malformed statement build to fail" >&2
  exit 1
fi
require_grep 'theorem: ill_typed (line 9)' "$tmpdir/statement-parse.log"
require_grep 'source: .*StatementTypeErrorScript.sml:9$' "$tmpdir/statement-parse.log"
require_grep 'at Absyn.Absyn:' "$tmpdir/statement-parse.log"

# A quotation constructed from a string has no source line.
sed -i '/^Theorem$/,$d' "$project/src/StatementTypeErrorScript.sml"
cat >> "$project/src/StatementTypeErrorScript.sml" <<'SML'
val _ = Q.store_thm_at DB.Unknown ("from_string", [QUOTE "(0:num) = T"], simp[]) (Context.snapshot ());
SML
check_statement_type_error no-statement-location 'at frag 0'

cat > "$project/src/ForeignQuote.sml" <<'SML'
structure ForeignQuote = struct
open HolKernel;
(* Keep the quotation on the same line as the unrelated statement.
   The names and coordinates agree, while the declared file differs. *)


val foreign = `(0:num) = T`;
end
SML
cat > "$project/src/StatementTypeErrorScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "StatementTypeError";
val _ = Q.store_thm_at (DB_dtype.mkloc ("ForeignQuote.sml", 6, true))
  ("unrelated", ForeignQuote.foreign, simp[]) (Context.snapshot ());

Theorem unrelated:
  T /\ T /\ T /\ T /\ T /\ T /\ T /\ T /\ T /\ T
Proof
  simp[]
QED
SML
check_statement_type_error foreign-statement-location 'line 7, character'
replace_once "$project/src/StatementTypeErrorScript.sml" '"ForeignQuote.sml", 6' \
  '"$(json-output)/src/StatementTypeErrorScript.sml", 7'
check_statement_type_error wrong-statement-line 'line 7, character'

cat > "$project/src/InterruptedStatementScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "InterruptedStatement";
Theorem interrupted:
  ^(let
      val _ = Lib.with_flag (Globals.interactive, true)
                (fn () => ignore (Q.store_thm_at DB.Unknown ("bad", `(0:num) = T`, simp[]) (Context.snapshot ()))) ()
              handle e => Feedback.output_ERR (Feedback.exn_to_string e)
      val _ = Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill)
    in boolSyntax.T end)
Proof
  simp[]
QED
SML
check_interrupted_statement() {
  local name=$1 exit_kind=$2
  shift 2
  if (cd "$project" && "$HOLBUILD_BIN" --json build --retain-debug-artifacts InterruptedStatementTheory) \
      > "$tmpdir/$name.stdout" 2> "$tmpdir/$name.stderr"; then
    echo "expected $name build to fail" >&2
    exit 1
  fi
  python3 - "$tmpdir/$name.stdout" "$exit_kind" "$@" <<'PY'
import json
import sys
from pathlib import Path

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines() if line.strip()]
message, = [e['message'] for e in events if e['event'] == 'error']
assert 'Q.store_thm_at' in message and 'Preterm.type-analysis' in message, message
assert ('HOL was killed by signal' in message) == (sys.argv[2] == 'signal'), message
event, = [e for e in events if e['event'] == 'node_failed']
failure = event['failure']
assert 'theorem' not in failure and 'source_line' not in failure, failure
log = Path(event['debug_artifacts']['log']).read_text()
marked = 'holbuild terminal theorem statement error: ' in log
assert marked == (sys.argv[3:] == ['marked']), log
PY
}

check_interrupted_statement statement-signal signal
sed -i 's/Posix.Process.kill .*/OS.Process.exit OS.Process.failure/' "$project/src/InterruptedStatementScript.sml"
check_interrupted_statement statement-exit exit

cat > "$project/src/InterruptedStatementScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "InterruptedStatement";
val _ = OS.Process.atExit (fn () =>
  Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill));
Theorem interrupted:
  (0:num) = T
Proof
  simp[]
QED
SML
check_interrupted_statement terminal-statement-signal signal marked
