#!/usr/bin/env python3
"""Replace the data load in a cached theory and update its manifest digest."""

from hashlib import sha256
from pathlib import Path
import re
import sys

cache, key, expression = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
entry = cache / "actions" / key / "manifest"
manifest = entry.read_text()
digest, = re.findall(r"^blob sml ([a-f0-9]{64})$", manifest, re.M)
source = (cache / "blobs" / digest).read_bytes()
original = b'OS.Path.base (#(FILE)) ^ ".dat"'
assert source.count(original) == 1
source = source.replace(original, expression.encode())
new_digest = sha256(source).hexdigest()
(cache / "blobs" / new_digest).write_bytes(source)
entry.write_text(manifest.replace(f"blob sml {digest}\n", f"blob sml {new_digest}\n"))
