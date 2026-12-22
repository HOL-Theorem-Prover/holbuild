#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

write_simple_project "$tmpdir/project" slow
printf 'tactic_timeout = 1.0\n' >> "$tmpdir/project/holproject.toml"
cat > "$tmpdir/project/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
fun slow_tac g = (OS.Process.sleep (Time.fromReal 0.7); ALL_TAC g);
Theorem slow_success:
  T
Proof
  slow_tac >> simp[]
QED
val _ = export_theory();
SML

(cd "$tmpdir/project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/build.log" 2>&1 ||
  { cat "$tmpdir/build.log" >&2; exit 1; }
log=$tmpdir/project/.holbuild/logs/current/slow/ATheory/build.log
collector=$HOLBUILD_ROOT/tools/slow-proof-steps.py
python3 "$collector" "$log" > "$tmpdir/steps.tsv" 2> "$tmpdir/coverage.log"
require_grep $'slow_success\t0\tstep\tok\t[0-9.]*\t1000.000\tslow_tac' "$tmpdir/steps.tsv"
require_grep '1/1 logs instrumented' "$tmpdir/coverage.log"

# Old build logs and restored actions without a retained original log are
# unknown coverage, not evidence of zero near-limit steps.
printf 'Saved theorem "old"\n' > "$tmpdir/old.log"
cat > "$tmpdir/batch.json" <<'JSON'
{"state":"done","actions":[{"theory":"slow:ATheory","input_key":"old","log_sha256":null}]}
JSON
python3 "$collector" "$tmpdir/old.log" --batch "$tmpdir/batch.json" \
  --cache-url https://unused.example.org > "$tmpdir/old.tsv" 2> "$tmpdir/old-coverage.log"
[[ $(wc -l < "$tmpdir/old.tsv") -eq 1 ]]
require_grep 'timings unavailable: slow:ATheory@old' "$tmpdir/old-coverage.log"
require_grep '0/2 logs instrumented' "$tmpdir/old-coverage.log"

# An evicted log blob must not discard earlier rows or skip later actions.
mkdir -p "$tmpdir/bin"
cat > "$tmpdir/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=
url=
while [[ $# -gt 0 ]]; do
  case $1 in
    --output) out=$2; shift 2 ;;
    *) url=$1; shift ;;
  esac
done
if [[ $url == */cas/000* ]]; then
  echo 'curl: (22) The requested URL returned error: 404' >&2
  exit 22
fi
if [[ $url == */cas/333* ]]; then
  printf 'holbuild: cone journal\n' > "$out"
  exit 0
fi
if [[ $url == */cas/444* ]]; then
  printf '%s\n' 'holbuild slow-proof-steps v1 coverage=executed limit_ms=1000.000' \
    $'holbuild slow-proof-step\tslow_failure\t0\tstep\tfailed\t1001.000\t1000.000\tslow_tac' > "$out"
  exit 0
fi
cp "$HOLBUILD_TEST_STEP_LOG" "$out"
SH
chmod +x "$tmpdir/bin/curl"
python3 - "$tmpdir/batch-fetch.json" <<'PY'
import json
import sys
actions = [dict(theory=name, input_key=name, log_sha256=sha)
           for name, sha in (("before", "1" * 64), ("missing", "0" * 64),
                             ("cached", None), ("after", "2" * 64),
                             ("failed-without-log", "1" * 64))]
with open(sys.argv[1], "w") as output:
    json.dump(dict(state="done", actions=actions), output)
PY
PATH="$tmpdir/bin:$PATH" HOLBUILD_TEST_STEP_LOG="$log" python3 "$collector" \
  --batch "$tmpdir/batch-fetch.json" --cache-url https://unused.example.org \
  > "$tmpdir/fetched.tsv" 2> "$tmpdir/fetched-coverage.log"
require_grep '^before@before' "$tmpdir/fetched.tsv"
require_grep '^after@after' "$tmpdir/fetched.tsv"
require_grep 'timings unavailable: missing@missing (curl exited 22:' "$tmpdir/fetched-coverage.log"
require_grep 'timings unavailable: cached@cached' "$tmpdir/fetched-coverage.log"
require_grep '3/5 logs instrumented' "$tmpdir/fetched-coverage.log"

cat > "$tmpdir/batch-retry.json" <<'JSON'
{"state":"done","actions":[
  {"theory":"before","input_key":"before","state":"done","timings":{"rebuilt":1},"log_sha256":null},
  {"theory":"after","input_key":"after","state":"done","timings":{"rebuilt":0},"log_sha256":"3333333333333333333333333333333333333333333333333333333333333333"},
  {"theory":"failed-without-log","input_key":"failed-without-log","state":"failed","last_failure":null,"timings":{"rebuilt":0},"log_sha256":"3333333333333333333333333333333333333333333333333333333333333333"},
  {"theory":"reattached","input_key":"reattached","state":"done","timings":{"rebuilt":0},"log_sha256":"3333333333333333333333333333333333333333333333333333333333333333","previous_execution_log_sha256":"1111111111111111111111111111111111111111111111111111111111111111"},
  {"theory":"legacy","input_key":"legacy","state":"done","previous_execution_log_sha256":"1111111111111111111111111111111111111111111111111111111111111111"}
]}
JSON
PATH="$tmpdir/bin:$PATH" HOLBUILD_TEST_STEP_LOG="$log" python3 "$collector" \
  --batch "$tmpdir/batch-fetch.json" --batch "$tmpdir/batch-retry.json" --cache-url https://unused.example.org \
  > "$tmpdir/retry.tsv" 2> "$tmpdir/retry-coverage.log"
require_no_grep '^before@before' "$tmpdir/retry.tsv"
require_grep '^after@after' "$tmpdir/retry.tsv"
require_grep $'^failed-without-log@failed-without-log\tslow_success\t' "$tmpdir/retry.tsv"
require_grep '^reattached@reattached' "$tmpdir/retry.tsv"
require_grep $'^legacy@legacy\tslow_success\t' "$tmpdir/retry.tsv"
require_grep '^timings unavailable: before@before' "$tmpdir/retry-coverage.log"

cat > "$tmpdir/batch-failed.json" <<'JSON'
{"state":"failed","actions":[
  {"theory":"new-failure","input_key":"new-failure","state":"failed","last_failure":"proof","timings":{"rebuilt":0},"log_sha256":"4444444444444444444444444444444444444444444444444444444444444444"},
  {"theory":"after","input_key":"after","state":"failed","last_failure":"tactic-timeout","timings":{"rebuilt":0},"log_sha256":"4444444444444444444444444444444444444444444444444444444444444444","previous_execution_log_sha256":"2222222222222222222222222222222222222222222222222222222222222222"},
  {"theory":"failed-without-log","input_key":"failed-without-log","state":"failed","last_failure":"proof","timings":{"rebuilt":0},"log_sha256":null},
  {"theory":"before","input_key":"before","state":"done","timings":{"rebuilt":0},"log_sha256":null,"previous_execution_log_missing":true},
  {"theory":"evicted","input_key":"evicted","state":"failed","last_failure":null,"timings":{"rebuilt":0},"log_sha256":null,"previous_execution_log_sha256":"1111111111111111111111111111111111111111111111111111111111111111"},
  {"theory":"expired","input_key":"expired","state":"failed","last_failure":"lease expired 3 times","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444","previous_execution_log_sha256":"1111111111111111111111111111111111111111111111111111111111111111"},
  {"theory":"expired-hashless","input_key":"expired-hashless","state":"failed","last_failure":"lease expired 3 times","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444","previous_execution_log_missing":true}
]}
JSON
PATH="$tmpdir/bin:$PATH" HOLBUILD_TEST_STEP_LOG="$log" python3 "$collector" \
  --batch "$tmpdir/batch-fetch.json" --batch "$tmpdir/batch-failed.json" --cache-url https://unused.example.org \
  > "$tmpdir/failed.tsv" 2> "$tmpdir/failed-coverage.log"
require_grep $'^new-failure@new-failure\tslow_failure\t0\tstep\tfailed\t' "$tmpdir/failed.tsv"
require_grep $'^after@after\tslow_failure\t0\tstep\tfailed\t' "$tmpdir/failed.tsv"
require_no_grep $'^after@after\tslow_success\t' "$tmpdir/failed.tsv"
require_no_grep '^before@before' "$tmpdir/failed.tsv"
require_no_grep '^failed-without-log@failed-without-log' "$tmpdir/failed.tsv"
require_grep '^timings unavailable: failed-without-log@failed-without-log' "$tmpdir/failed-coverage.log"
require_grep $'^evicted@evicted\tslow_success\t' "$tmpdir/failed.tsv"
require_grep $'^expired@expired\tslow_success\t' "$tmpdir/failed.tsv"
require_no_grep '^expired-hashless@expired-hashless' "$tmpdir/failed.tsv"
require_grep '^timings unavailable: expired-hashless@expired-hashless' "$tmpdir/failed-coverage.log"

cat > "$tmpdir/batch-cancelled.json" <<'JSON'
{"state":"cancelled","actions":[
  {"theory":"after","input_key":"after","state":"cancelled","last_failure":"deadline","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444","previous_execution_log_sha256":"2222222222222222222222222222222222222222222222222222222222222222"},
  {"theory":"history-only","input_key":"history-only","state":"cancelled","previous_execution_log_sha256":"1111111111111111111111111111111111111111111111111111111111111111"},
  {"theory":"before","input_key":"before","state":"cancelled","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444","previous_execution_log_missing":true},
  {"theory":"failed-without-log","input_key":"failed-without-log","state":"cancelled","last_failure":"deadline","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444"},
  {"theory":"stopped","input_key":"stopped","state":"cancelled","log_sha256":"4444444444444444444444444444444444444444444444444444444444444444"}
]}
JSON
PATH="$tmpdir/bin:$PATH" HOLBUILD_TEST_STEP_LOG="$log" python3 "$collector" \
  --batch "$tmpdir/batch-fetch.json" --batch "$tmpdir/batch-cancelled.json" --cache-url https://unused.example.org \
  > "$tmpdir/cancelled.tsv" 2> "$tmpdir/cancelled-coverage.log"
require_grep $'^after@after\tslow_success\t' "$tmpdir/cancelled.tsv"
require_no_grep $'^after@after\tslow_failure\t' "$tmpdir/cancelled.tsv"
require_grep $'^history-only@history-only\tslow_success\t' "$tmpdir/cancelled.tsv"
require_no_grep '^before@before' "$tmpdir/cancelled.tsv"
require_grep '^timings unavailable: before@before' "$tmpdir/cancelled-coverage.log"
require_grep $'^stopped@stopped\tslow_failure\t0\tstep\tfailed\t' "$tmpdir/cancelled.tsv"
require_grep $'^failed-without-log@failed-without-log\tslow_success\t' "$tmpdir/cancelled.tsv"

PATH="$tmpdir/bin:$PATH" HOLBUILD_TEST_STEP_LOG="$log" python3 "$collector" \
  --batch "$tmpdir/batch-failed.json" --batch "$tmpdir/batch-cancelled.json" --cache-url https://unused.example.org \
  > "$tmpdir/missing.tsv" 2> "$tmpdir/missing-coverage.log"
require_no_grep '^failed-without-log@failed-without-log' "$tmpdir/missing.tsv"
require_grep '^timings unavailable: failed-without-log@failed-without-log' "$tmpdir/missing-coverage.log"
