"""Extend a full-install action with independent cache entries."""

from hashlib import sha256
from pathlib import Path
import sys


def store_blob(store: Path, payload: bytes) -> str:
    digest = sha256(payload).hexdigest()
    (store / digest).write_bytes(payload)
    return digest


def cache_entry(cache: Path, key: str, manifest: str) -> None:
    action = cache / "actions" / key
    action.mkdir(parents=True)
    (action / "manifest").write_text(manifest)


root = Path(sys.argv[1])
cas = root / "remote" / "cas"
cache = root / "install-cache"
blobs = cache / "blobs"
blobs.mkdir(parents=True)
source_spec = (cas / sys.argv[2]).read_text()
c_key = sys.argv[3]
manifest = (root / f"{c_key}.manifest").read_text()
sig_hash = next(line.split()[2] for line in manifest.splitlines() if line.startswith("blob sig "))
dat_hash = next(line.split()[2] for line in manifest.splitlines() if line.startswith("blob dat "))
signature = (cas / sig_hash).read_bytes()
c_dep = next(line for line in source_spec.splitlines() if line.startswith("dep theory light:CTheory "))
cold_deps = []
for number in range(17):
    name = f"Cold{number}Theory"
    key = sha256(name.encode()).hexdigest()
    cold_sig = store_blob(cas, signature + f"\n(* {name} *)\n".encode())
    cache_entry(cache, key, manifest.replace(c_key, key).replace(sig_hash, cold_sig))
    cold_deps.append(f"dep theory light:{name} .holbuild/obj/src/{name} {key}")
(root / "install-width.spec").write_text(source_spec.replace(c_dep, "\n".join([*cold_deps, c_dep])))

bad_dat = store_blob(blobs, b"invalid theory data")
missing_deps = []
expected = []
for number in range(4):
    name = f"Missing{number}Theory"
    key = sha256(name.encode()).hexdigest()
    if number % 2:
        cache_entry(cache, key, manifest.replace(c_key, key).replace(dat_hash, bad_dat))
    missing_deps.append(f"dep theory light:{name} .holbuild/obj/src/{name} {key}")
    expected.append(f"theory {key}")
(root / "install-missing.spec").write_text(source_spec.replace(c_dep, "\n".join([*missing_deps, c_dep])))
(root / "install-missing.expected").write_text(f"missing={expected[0]}\nmissing-more={','.join(expected[1:])}\n")
