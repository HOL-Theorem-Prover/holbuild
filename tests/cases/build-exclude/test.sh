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
mkdir -p "$project/src/a" "$project/src/b"
write_simple_project "$project" exclude
cat >> "$project/holproject.toml" <<'TOML'
exclude = ["src/generated"]
exclude_globs = ["*/selftest.sml"]
TOML
cat > "$project/src/a/selftest.sml" <<'SML'
val x = 1;
SML
cat > "$project/src/b/selftest.sml" <<'SML'
val x = 2;
SML
mkdir -p "$project/src/generated"
cat > "$project/src/generated/Generated.sml" <<'SML'
val generated = 1;
SML
cat > "$project/src/Keep.sml" <<'SML'
val keep = 1;
SML
mkdir -p "$project/src/local"
cat > "$project/src/local/MachineOnly.sml" <<'SML'
val machine_only = 1;
SML
printf 'val local_glob = 1;\n' > "$project/src/b/Test.sml"
cat > "$project/.holconfig.toml" <<'TOML'
[build]
exclude = ["src/local"]
exclude_globs = ["src/?/Test.sml"]
TOML

(cd "$project" && "$HOLBUILD_BIN" context) > "$tmpdir/context.log"
require_grep "exclude: src/generated, src/local" "$tmpdir/context.log"
require_grep "exclude_globs: \*/selftest.sml, src/?/Test.sml" "$tmpdir/context.log"
(cd "$project" && "$HOLBUILD_BIN" build --dry-run) > "$tmpdir/dry.log"
require_grep "Keep (sml, package exclude)" "$tmpdir/dry.log"
if grep -Eq "selftest|Generated|MachineOnly|Test \(sml" "$tmpdir/dry.log"; then
  echo "excluded source appeared in dry-run plan" >&2
  exit 1
fi

expect_glob_error() {
  local field=$1
  if (cd "$project" && "$HOLBUILD_BIN" context) > "$tmpdir/glob.log" 2>&1; then
    echo "$field accepted a wildcard" >&2
    exit 1
  fi
  require_grep "$field rejects glob pattern .*use $field"'_globs' "$tmpdir/glob.log"
}

cp "$project/holproject.toml" "$tmpdir/project.toml"
for glob in 'src/local/*' 'src/?/Test.sml'; do
  sed "s|src/generated|$glob|" "$tmpdir/project.toml" > "$project/holproject.toml"
  expect_glob_error 'build.exclude'
  cp "$tmpdir/project.toml" "$project/holproject.toml"
  printf '[build]\nexclude = ["%s"]\n' "$glob" > "$project/.holconfig.toml"
  expect_glob_error '\.holconfig\.toml build.exclude'
  rm "$project/.holconfig.toml"
done
