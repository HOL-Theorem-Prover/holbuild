#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

entry=$tmpdir/entry
hol=$entry/hol
mkdir -p "$hol"
printf 'tracked\n' > "$hol/source"
init_git_repo "$hol" >/dev/null
git -C "$hol" config --local core.filemode false
git -C "$hol" config --local --add remote.mirror.url 'https://builder@example.invalid/HOL'
git -C "$hol" config --local --add remote.mirror.url 'https://example.invalid/backup'
git -C "$hol" config --local remote.mirror.pushurl 'https://builder@example.invalid/push'
git -C "$hol" config --local 'url.https://builder@example.invalid/.insteadof' 'https://example.invalid/'
git -C "$hol" config --local 'http.https://builder@example.invalid/.sslverify' true
mkdir -p "$hol/.git/logs"
printf 'local history\n' >> "$hol/.git/logs/HEAD"
printf 'local fetch state\n' > "$hol/.git/FETCH_HEAD"
cp "$hol/.git/config" "$hol/.git/config.lock"
cp "$hol/.git/config" "$tmpdir/original-config"
chmod a-w "$hol/.git/config"

cat > "$tmpdir/archive.sml" <<'SML'
fun env name = valOf (OS.Process.getEnv name);
val _ = OS.FileSys.chDir (env "HOLBUILD_ROOT");
use "sml/holbuild-script.sml";
val identity = "archive fixture";
val archive_path = env "ARCHIVE_PATH";
val _ = HolbuildToolchainArchive.create_archive
  {entry_dir = env "TEST_ENTRY", identity = identity, archive_path = archive_path};
val staging_dir = HolbuildToolchainArchive.stage_archive
  {archive_path = archive_path, identity = identity, final_dir = env "RESTORE_PATH"};
val _ = HolbuildToolchainArchive.install_staged
  {staging_dir = staging_dir, final_dir = env "RESTORE_PATH"};
val _ = HolbuildToolchainArchive.create_archive
  {entry_dir = env "RESTORE_PATH", identity = identity, archive_path = archive_path ^ ".roundtrip"};
SML

archive() (
  cd "$tmpdir"
  TEST_ENTRY="$entry" ARCHIVE_PATH="$tmpdir/archive.tar" RESTORE_PATH="$tmpdir/$1" \
    "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/archive.sml"
)

archive restored > "$tmpdir/archive.log" 2>&1 ||
  { cat "$tmpdir/archive.log" >&2; exit 1; }

cmp "$tmpdir/archive.tar" "$tmpdir/archive.tar.roundtrip"
restored=$tmpdir/restored/hol
git -C "$restored" config --local --get-all remote.mirror.url > "$tmpdir/actual-urls"
printf '%s\n' 'https://example.invalid/HOL' 'https://example.invalid/backup' > "$tmpdir/expected-urls"
diff -u "$tmpdir/expected-urls" "$tmpdir/actual-urls"
[[ $(git -C "$restored" config --local --get remote.mirror.pushurl) = 'https://example.invalid/push' ]]
[[ $(git -C "$restored" config --local --get core.filemode) = false ]]
status=$(git -C "$restored" status --porcelain)
[[ -z "$status" ]]
[[ ! -e "$restored/.git/logs" && ! -e "$restored/.git/FETCH_HEAD" && ! -e "$restored/.git/config.lock" ]]
if LC_ALL=C grep -aq 'builder@example.invalid' "$tmpdir/archive.tar"; then
  echo "archive still contains the original URL" >&2
  exit 1
fi
cmp "$hol/.git/config" "$tmpdir/original-config"

rm "$hol/.git/config.lock" "$tmpdir/archive.tar"
chmod u+w "$hol/.git/config"
git config --file "$hol/.git/fixture-include" core.filemode false
git -C "$hol" config --local include.path fixture-include
if archive restored-with-include > "$tmpdir/include.log" 2>&1; then
  echo "published a toolchain with an included Git config" >&2
  exit 1
fi
require_grep 'cannot archive toolchain Git config with includes' "$tmpdir/include.log"
[[ ! -e "$tmpdir/archive.tar" ]]
