#!/usr/bin/env bash

require_file() {
  local path=$1
  [[ -f "$path" ]] || { echo "missing expected file: $path" >&2; exit 1; }
}

require_no_file() {
  local path=$1
  if [[ -e "$path" ]]; then
    echo "unexpected file exists: $path" >&2
    exit 1
  fi
}

require_grep() {
  local pattern=$1
  local path=$2
  grep -q "$pattern" "$path" || {
    echo "missing expected pattern '$pattern' in $path:" >&2
    tail -n 40 "$path" >&2 || true
    exit 1
  }
}

require_no_grep() {
  local pattern=$1 path=$2
  if grep -q -- "$pattern" "$path"; then
    echo "unexpected pattern '$pattern' in $path" >&2
    cat "$path" >&2
    exit 1
  fi
}

make_temp_dir() {
  mktemp -d "${TMPDIR:-/tmp}/holbuild-test.XXXXXX"
}

cleanup_temp_dir() {
  local dir=$1 status=$2
  local keep=${HOLBUILD_KEEP_TEST_LOGS:-}
  # Open directories before descending, without changing linked cache files.
  find "$dir" -type d ! -perm -0700 -exec chmod u+rwx {} \; -o \
    -type f -links 1 ! -perm -0600 -exec chmod u+rw {} + 2>/dev/null || true
  if [[ "$keep" == all || ( "$status" != 0 && -n "$keep" && "$keep" != 0 && "$keep" != false ) ]]; then
    if [[ "$keep" != all ]]; then
      find "$dir" -mindepth 1 -type d \( -name checkpoint-store -o \
        \( -name cas -exec sh -c '
          marker=${1%/*}/.holbuild-test-remote-cache
          [ ! -L "$marker" ] && [ -f "$marker" ]
        ' sh {} \; \) \) -prune -exec rm -rf {} + || true
    fi
    echo "keeping holbuild test temp dir: $dir" >&2
  else
    rm -rf "$dir"
  fi
}

replace_once() {
  python3 - "$@" <<'PYTHON'
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
assert text.count(sys.argv[2]) == 1, sys.argv[2]
path.write_text(text.replace(sys.argv[2], sys.argv[3]))
PYTHON
}

age_paths() {
  python3 - "$@" <<'PY'
import os, sys, time
when = time.time() - float(sys.argv[1]) * 86400
for path in sys.argv[2:]:
    os.utime(path, (when, when))
PY
}

# cleanup_pids SIGNAL [PID...]; pass arrays as ${pids[@]+"${pids[@]}"} under Bash 3.2 with set -u.
cleanup_pids() {
  local pid
  for pid in ${2+"${@:2}"}; do
    [[ -n "$pid" ]] || continue
    kill "-$1" "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}

cleanup_test_server() {
  cleanup_pids TERM "$2"
  cleanup_temp_dir "$1" "$3"
}

# Wait for EXPECTED matching lines while PID is alive, printing the log on failure.
wait_for_log_count() {
  local pattern=$1 path=$2 expected=$3 timeout=$4 pid=$5
  local deadline=$((SECONDS + timeout))
  local count
  while (( SECONDS < deadline )); do
    count=$(grep -c -- "$pattern" "$path" 2>/dev/null || true)
    if (( count >= expected )); then
      return 0
    fi
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      echo "watch process exited while waiting for '$pattern' count $expected" >&2
      cat "$path" >&2 || true
      exit 1
    fi
    sleep 0.25
  done
  echo "timed out waiting for '$pattern' count $expected in $path" >&2
  cat "$path" >&2 || true
  exit 1
}

# Read COLUMN of FILE's action row for THEORY.
action_field() {
  awk -v want="$2" -v col="$3" '$1 == "action" && $5 == want { print $col }' "$1"
}

# Read the log blob hash from an exec-action result.
result_log_hash() {
  sed -n 's/^log=\([0-9a-f]*\) .*/\1/p' "$1"
}

exec_action_phases() {
  # The sourcing test case sets tmpdir.
  # shellcheck disable=SC2154
  sed -n 's/^phase-ms=//p' "$tmpdir/$1.result" | tr ',' '\n'
}

plan_input_key() {
  awk -v want="$2" '/^[^ ]/ { name = $1 } $1 == "input_key:" && name == want { print $2 }' "$1"
}

exec_action_client() {
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@")
}

exec_action_cache_key() {
  printf 'holbuild-remote-ac-v1\n%s\n' "$1" | sha256sum | cut -d' ' -f1
}

start_remote_cache_server() {
  local root=$1
  local state_dir=$2
  local control_dir=${3:-}
  local port=${4:-0}
  local lib_dir port_file
  lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  port_file=$state_dir/server.port
  request_log=$state_dir/requests.log
  mkdir -p "$root" "$state_dir"
  [[ -z "$control_dir" ]] || mkdir -p "$control_dir"
  : > "$request_log"
  python3 "$lib_dir/fixtures/remote_cache_server.py" \
    "$root" "$port_file" "$request_log" "$control_dir" "$port" &
  # The sourcing test case uses this PID for cleanup.
  # shellcheck disable=SC2034
  server_pid=$!
  for _ in {1..100}; do
    [[ -s "$port_file" ]] && break
    sleep 0.01
  done
  [[ -s "$port_file" ]] || {
    echo "remote cache server did not start" >&2
    return 1
  }
  remote_url="http://127.0.0.1:$(< "$port_file")"
}

holbuild_pinned_hol_rev() {
  if [[ -n "${HOLBUILD_TEST_HOL_REV:-}" ]]; then
    printf '%s\n' "$HOLBUILD_TEST_HOL_REV"
  else
    tr -d '[:space:]' < "${HOLBUILD_ROOT:?HOLBUILD_ROOT not set}/vendor/hol/REV"
  fi
}

write_schema2_prelude() {
  cat <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[dependencies.hol]
git = "${HOLBUILD_TEST_HOL_GIT:-https://github.com/HOL-Theorem-Prover/HOL.git}"
rev = "$(holbuild_pinned_hol_rev)"

TOML
}

write_action_theorem() {
  local project=$1 theory=$2 ancestors=$3 theorem=$4 proof=$5
  {
    printf 'Theory %s\n' "$theory"
    if [[ -n "$ancestors" ]]; then printf 'Ancestors %s\n' "$ancestors"; fi
    printf '\nTheorem %s:\n  T\nProof\n  %s\nQED\n' "$theorem" "$proof"
  } > "$project/src/${theory}Script.sml"
}

# Create a schema-2 project with one src member and the pinned HOL dependency.
write_simple_project() {
  local project=$1 name=$2
  mkdir -p "$project/src"
  cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "$name"

[build]
members = ["src"]
TOML
}

init_git_repo() {
  local dir=$1
  git -C "$dir" init -q
  git -C "$dir" symbolic-ref HEAD refs/heads/master
  git -C "$dir" config user.email test@example.invalid
  git -C "$dir" config user.name "holbuild test"
  git -C "$dir" config commit.gpgsign false
  git -C "$dir" add .
  git -C "$dir" commit -q --no-gpg-sign -m init
  git -C "$dir" rev-parse HEAD
}

link_hol_toolchain_cache() {
  local cache=$1
  mkdir -p "$cache"
  if [[ -n "${HOLBUILD_TEST_GLOBAL_CACHE:-}" && -d "$HOLBUILD_TEST_GLOBAL_CACHE/hol-toolchains" && ! -e "$cache/hol-toolchains" ]]; then
    ln -s "$HOLBUILD_TEST_GLOBAL_CACHE/hol-toolchains" "$cache/hol-toolchains"
  fi
  if [[ -n "${HOLBUILD_TEST_GLOBAL_CACHE:-}" && ! -e "$cache/toolchain-trust" ]]; then
    mkdir -p "$HOLBUILD_TEST_GLOBAL_CACHE/toolchain-trust"
    ln -s "$HOLBUILD_TEST_GLOBAL_CACHE/toolchain-trust" "$cache/toolchain-trust"
  fi
}

use_case_cache() {
  local cache=$1
  link_hol_toolchain_cache "$cache"
  export HOLBUILD_CACHE="$cache"
}

# Publish a correctly addressed blob with a truncated header in a fixture cache.
truncate_cached_theory_header() {
  local cache=$1 key=$2 hash
  local manifest=$cache/actions/$key/manifest
  printf '%s' '(theory ("Child") (core-data' > "$cache/truncated.dat"
  hash=$(sha256sum "$cache/truncated.dat" | cut -d' ' -f1)
  mv "$cache/truncated.dat" "$cache/blobs/$hash"
  sed "s/^blob dat .*/blob dat $hash/" "$manifest" > "$manifest.truncated"
  mv "$manifest.truncated" "$manifest"
}

fake_hol_build_count() {
  wc -l < "$1" | tr -d ' '
}

# A fake HOL checkout whose bin/build produces a minimal toolchain without
# Poly/ML. Gates: HOLBUILD_TEST_BUILD_EVENT/GATE pause the build, and
# HOLBUILD_TEST_FAKE_HOL_EVENT/GATE pause the built bin/hol.
# HOLBUILD_TEST_BUILD_COUNT, if set, counts the builds.
write_fake_hol() {
  local hol=$1
  mkdir -p "$hol"
  mkdir -p "$hol/bin" "$hol/tools/build" "$hol/tools/sequences" "$hol/src/runtime"
  cat > "$hol/.gitignore" <<'EOF'
/bin/hol
/bin/Holmake
/bin/hol.state
/sigobj
/configured
/built
**/.hol/locks/
EOF
  cat > "$hol/tools/smart-configure.sml" <<'EOF'
(* The fake Poly/ML executable records configuration. *)
EOF
  printf '#include sequences/upto-hol\nsrc/runtime\n' > "$hol/tools/build/build-sequence"
  printf 'fake upto-hol sequence\n' > "$hol/tools/sequences/upto-hol"
  cat > "$hol/src/runtime/Runtime.sml" <<'EOF'
val restored_runtime = true
EOF
  cat > "$hol/bin/build" <<'SH'
#!/usr/bin/env sh
set -eu
# exec-action builds confined, without the test's environment or files.
if [ -n "${HOLBUILD_TEST_BUILD_COUNT:-}" ]; then
  printf 'build %s\n' "$*" >> "$HOLBUILD_TEST_BUILD_COUNT"
fi
if [ "${HOLBUILD_TEST_FAIL_LOCAL_BUILD:-}" = 1 ]; then
  exit 71
fi
# The gate is opened before the event, so a release written after the event
# reaches this build even if the writer closes before it reads.
if [ -n "${HOLBUILD_TEST_BUILD_GATE:-}" ]; then
  exec 3<>"$HOLBUILD_TEST_BUILD_GATE"
fi
if [ -n "${HOLBUILD_TEST_BUILD_EVENT:-}" ]; then
  printf 'observed\n' > "$HOLBUILD_TEST_BUILD_EVENT"
fi
if [ -n "${HOLBUILD_TEST_BUILD_GATE:-}" ]; then
  read -r _ <&3
  exec 3<&-
fi
# Not touch: a confined build cannot set file times.
: > built
mkdir -p bin sigobj src/runtime/.hol/locks
printf 'fake-state\n' > bin/hol.state
printf 'volatile\n' > src/runtime/.hol/locks/owner
cat > bin/hol <<'HOL'
#!/usr/bin/env sh
set -eu
state=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --holstate) state=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$state" ] && ! grep -qx 'fake-state' "$state"; then
  exit 72
fi
if [ -n "${HOLBUILD_TEST_FAKE_HOL_EVENT:-}" ]; then
  printf 'observed\n' > "$HOLBUILD_TEST_FAKE_HOL_EVENT"
fi
if [ -n "${HOLBUILD_TEST_FAKE_HOL_GATE:-}" ]; then
  cat "$HOLBUILD_TEST_FAKE_HOL_GATE" >/dev/null
fi
exit 0
HOL
chmod +x bin/hol
cat > bin/Holmake <<'HOLMAKE'
#!/usr/bin/env sh
set -eu
for source in "$@"; do
  case "$source" in
    *Script.sml) : > "${source%Script.sml}Theory.uo" ;;
  esac
done
HOLMAKE
chmod +x bin/Holmake
# HOL bakes its build directory as getcwd reports it, symlinks resolved.
ln -s "$(pwd -P)/src/runtime/Runtime.sml" sigobj/Runtime.uo
SH
  chmod +x "$hol/bin/build"
}

# Fake poly/polyc for HOLBUILD_POLY/HOLBUILD_POLYC, pairing with write_fake_hol.
write_fake_poly() {
  local fakebin=$1
  mkdir -p "$fakebin"
  cat > "$fakebin/poly" <<'SH'
#!/usr/bin/env sh
set -eu
if [ "${1:-}" = -v ]; then
  printf 'Poly/ML 1.0 Release    RTS version: Fake-1.0 (Git version v1.0)\n'
  exit 0
fi
touch configured
SH
  chmod +x "$fakebin/poly"
  cat > "$fakebin/polyc" <<'SH'
#!/usr/bin/env sh
set -eu
out=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ]
cat > "$out" <<'ANALYSER'
#!/usr/bin/env sh
set -eu
if [ "${1:-}" = --version ]; then
  printf 'holbuild-hol-analyser holbuild-hol-analyser-v2\n'
  exit 0
fi
response=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --response) response=$2; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$response" ]
printf 'version 1\nok\nend\n' > "$response"
ANALYSER
chmod +x "$out"
SH
  chmod +x "$fakebin/polyc"
}
