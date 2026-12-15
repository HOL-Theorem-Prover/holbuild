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
write_simple_project "$project" build-roots
cat >> "$project/holproject.toml" <<'TOML'
roots = ["src/MainScript.sml"]
TOML
cat > "$project/src/DepScript.sml" <<'SML'
Theory Dep

Theorem dep_thm:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML
cat > "$project/src/MainScript.sml" <<'SML'
Theory Main
Ancestors Dep

Theorem main_thm:
  T
Proof
  simp[DepTheory.dep_thm]
QED

val _ = export_theory();
SML
cat > "$project/src/ExtraScript.sml" <<'SML'
Theory Extra

val _ = raise Fail "default build should not build ExtraTheory";

val _ = export_theory();
SML

(cd "$project" && "$HOLBUILD_BIN" context) > "$tmpdir/context.log"
require_grep "roots: src/MainScript.sml" "$tmpdir/context.log"

missing_root=$tmpdir/missing-root
mkdir -p "$missing_root/src"
cat > "$missing_root/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "missing-root"

[build]
members = ["src/DepScript.sml"]
roots = ["src/MainScript.sml"]
TOML
cp "$project/src/DepScript.sml" "$missing_root/src/DepScript.sml"
cp "$project/src/MainScript.sml" "$missing_root/src/MainScript.sml"
if (cd "$missing_root" && "$HOLBUILD_BIN" build --dry-run) > "$tmpdir/missing-root.log" 2>&1; then
  echo "root outside members unexpectedly succeeded" >&2
  exit 1
fi
require_grep "unknown build root: missing-root:src/MainScript.sml" "$tmpdir/missing-root.log"

(cd "$project" && "$HOLBUILD_BIN" build) > "$tmpdir/default.log" 2> "$tmpdir/default.err"
if grep -q "discoverable theory script(s) are not reachable from build.roots" "$tmpdir/default.err"; then
  echo "unreachable root warnings should be opt-in" >&2
  exit 1
fi
(cd "$project" && "$HOLBUILD_BIN" build --dry-run --warn-unreachable) > "$tmpdir/warn-unreachable.log" 2> "$tmpdir/warn-unreachable.err"
require_grep "discoverable theory script(s) are not reachable from build.roots" "$tmpdir/warn-unreachable.err"
require_grep "unreachable: build-roots:src/ExtraScript.sml (ExtraTheory)" "$tmpdir/warn-unreachable.err"

if (cd "$project" && "$HOLBUILD_BIN" build --deny-unreachable) > "$tmpdir/deny.log" 2>&1; then
  echo "build with unreachable script unexpectedly succeeded" >&2
  exit 1
fi
require_grep 'unreachable: build-roots:src/ExtraScript.sml (ExtraTheory)' "$tmpdir/deny.log"
(cd "$project" && "$HOLBUILD_BIN" build --deny-unreachable MainTheory) > "$tmpdir/explicit-deny.log" 2>&1
require_no_grep 'unreachable:' "$tmpdir/explicit-deny.log"
require_file "$project/.holbuild/obj/src/DepTheory.dat"
require_file "$project/.holbuild/obj/src/MainTheory.dat"
if [[ -e "$project/.holbuild/obj/src/ExtraTheory.dat" ]]; then
  echo "default build ignored build.roots and built ExtraTheory" >&2
  exit 1
fi

if (cd "$project" && "$HOLBUILD_BIN" build ExtraTheory) > "$tmpdir/extra.log" 2>&1; then
  echo "explicit ExtraTheory unexpectedly succeeded" >&2
  exit 1
fi
require_grep "default build should not build ExtraTheory" "$tmpdir/extra.log"

# Path-shaped command-line targets resolve against the current directory.
if (cd "$project/src" && "$HOLBUILD_BIN" build ExtraScript.sml) > "$tmpdir/extra-path.log" 2>&1; then
  echo "explicit ExtraScript.sml path unexpectedly succeeded" >&2
  exit 1
fi
require_grep "default build should not build ExtraTheory" "$tmpdir/extra-path.log"
(cd "$project" && "$HOLBUILD_BIN" build src/MainScript.sml) > "$tmpdir/main-path.log" 2>&1
if (cd "$project" && "$HOLBUILD_BIN" build src/MissingScript.sml) > "$tmpdir/missing-path.log" 2>&1; then
  echo "missing path target unexpectedly succeeded" >&2
  exit 1
fi
require_grep "build target path is not a known source: src/MissingScript.sml" "$tmpdir/missing-path.log"

# build.roots also accepts logical names.
named_root=$tmpdir/named-root
mkdir -p "$named_root/src"
sed 's|roots = \["src/MainScript.sml"\]|roots = ["MainTheory"]|' "$project/holproject.toml" > "$named_root/holproject.toml"
require_grep 'roots = \["MainTheory"\]' "$named_root/holproject.toml"
cp "$project/src/"*.sml "$named_root/src/"
(cd "$named_root" && "$HOLBUILD_BIN" build) > "$tmpdir/named-root.log" 2>&1
require_file "$named_root/.holbuild/obj/src/MainTheory.dat"
if [[ -e "$named_root/.holbuild/obj/src/ExtraTheory.dat" ]]; then
  echo "logical-name root built ExtraTheory" >&2
  exit 1
fi

# If [build] exists but omits members, members still defaults to ["."].
# Source discovery should skip hidden files/directories, unreadable dirs, and symlink dirs.
dot=$tmpdir/dot
symlink_target=$tmpdir/symlink-target
mkdir -p "$dot/.hidden" "$dot/noaccess" "$symlink_target"
ln -s "$symlink_target" "$dot/linked-dir"
chmod 000 "$dot/noaccess"
cat > "$dot/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "build-roots-dot"

[build]
roots = ["MainScript.sml"]
TOML
cat > "$dot/MainScript.sml" <<'SML'
Theory Main

Theorem main_thm:
  T
Proof
  simp[]
QED

val _ = export_theory();
SML
cat > "$dot/.HiddenScript.sml" <<'SML'
this hidden file should not be parsed
SML
cat > "$dot/.hidden/BadScript.sml" <<'SML'
this hidden directory should not be scanned
SML
cat > "$symlink_target/BadScript.sml" <<'SML'
this symlink directory should not be scanned
SML

(cd "$dot" && "$HOLBUILD_BIN" build --deny-unreachable) > "$tmpdir/dot.log" 2>&1
require_file "$dot/.holbuild/obj/MainTheory.dat"

require_no_grep 'unreachable:' "$tmpdir/dot.log"

rootless=$tmpdir/rootless
write_simple_project "$rootless" rootless
cp "$project/src/"{Main,Dep}Script.sml "$rootless/src/"
(cd "$rootless" && "$HOLBUILD_BIN" build --deny-unreachable) > "$tmpdir/rootless.log" 2>&1
require_file "$rootless/.holbuild/obj/src/MainTheory.dat"
require_no_grep 'unreachable:' "$tmpdir/rootless.log"
