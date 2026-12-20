#!/usr/bin/env bash

copy_test_toolchain() {
  python3 - "$1" "$2" <<'PY'
import sys
from pathlib import Path
from shutil import copy2, copytree, ignore_patterns

source, destination = map(Path, sys.argv[1:])
destination.mkdir(parents=True)
for name in ("build.ok", "manifest", "hol-source.manifest.toml", "hol-source.members", "theory-toolchain"):
    copy2(source / name, destination / name)

# Keep the internal HOL links, including sigobj, and give the fixture its
# own executables directory and base state inode.
ignore = ignore_patterns("*.lock")
copytree(source / "hol", destination / "hol", symlinks=True, ignore=ignore)
bin_dir = destination / "hol/bin"
if bin_dir.is_symlink():
    bin_dir.unlink()
    copytree(source / "hol/bin", bin_dir, symlinks=True, ignore=ignore)
state = bin_dir / "hol.state"
if state.is_symlink():
    state.unlink()
    copy2(source / "hol/bin/hol.state", state)
if (any(path.is_symlink() for path in (destination / "hol", bin_dir, state))
        or state.resolve(strict=True) != destination.resolve(strict=True) / "hol/bin/hol.state"):
    sys.exit(f"base state is not private to {destination}: {state}")
PY
}
