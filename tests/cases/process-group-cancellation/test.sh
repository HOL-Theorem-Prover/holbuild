#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

poly=$(command -v "${HOLBUILD_POLY:-poly}")
export HOLBUILD_PROCESS_TEST_PS
HOLBUILD_PROCESS_TEST_PS=$(command -v ps)
export HOLBUILD_PROCESS_TEST_PS_CALLS="$tmpdir/ps-calls"

# The checks take every free descriptor.
ulimit -n 256

# Runs the checks in their own directory, with PATH set to $2.
check() {
  mkdir "$tmpdir/$1"
  HOLBUILD_PROCESS_TEST_DIR="$tmpdir/$1" PATH="$2" \
    "$poly" -q --error-exit --script "$SCRIPT_DIR/check.sml" > "$tmpdir/$1.log" 2>&1 || {
    cat "$tmpdir/$1.log" >&2
    if [[ -f "$tmpdir/ps-calls" ]]; then
      echo "Linux watcher ps executions: $(wc -l < "$tmpdir/ps-calls")" >&2
    fi
    exit 1
  }
  require_grep "process-group cancellation tests passed" "$tmpdir/$1.log"
}

# Makes a PATH with a ps that only records its calls, and the tools in $2...
tools() {
  local dir=$1 tool
  shift
  mkdir "$dir"
  for tool in sh sleep "$@"; do
    ln -s "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/ps" <<'SH'
#!/bin/sh
printf 'called\n' >> "$HOLBUILD_PROCESS_TEST_PS_CALLS"
exit 127
SH
  chmod +x "$dir/ps"
}

if [[ -r /proc/self/stat ]]; then
  if command -v setsid >/dev/null && command -v flock >/dev/null; then
    tools "$tmpdir/utilities-bin" setsid flock
    check utilities "$tmpdir/utilities-bin"
  fi
  tools "$tmpdir/perl-bin" perl
  check perl "$tmpdir/perl-bin"
  [[ ! -e "$tmpdir/ps-calls" ]] || { echo "Linux watcher invoked ps" >&2; exit 1; }
  echo "Linux watcher ps executions: 0"
else
  check system "$PATH"
fi

# Starts a child from directory $1 with PATH set to $2.
start_from() {
  START_DIR="$1" PATH="$2" "$poly" -q --error-exit --script "$tmpdir/start.sml" > "$tmpdir/start.log" 2>&1
}
cat > "$tmpdir/start.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "START_DIR"));
val _ = OS.Process.exit (HolbuildProcessGroup.run_shell "exit 0")
        handle HolbuildProcessGroup.Error message => (print message; OS.Process.exit OS.Process.failure);
SML
mkdir "$tmpdir/no-tools" "$tmpdir/current"
ln -s "$(command -v perl)" "$tmpdir/current/perl"
for path in '' "$tmpdir/no-tools"; do
  if start_from "$tmpdir/no-tools" "$path"; then echo "a child started without setsid or perl" >&2; exit 1; fi
  require_grep "neither setsid nor perl is available on PATH" "$tmpdir/start.log"
done
# An empty entry is the current directory.
for path in '' ":$tmpdir/no-tools" "$tmpdir/no-tools:"; do
  start_from "$tmpdir/current" "$path" || { cat "$tmpdir/start.log" >&2; exit 1; }
done
