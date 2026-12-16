#!/usr/bin/env python3
"""shared_heap_claim.py ENTRY SECONDS: rewrites ENTRY, a shared heap
claim's remote cache action entry, to the same claim taken at SECONDS."""

import hashlib
import sys
from pathlib import Path


def claim_at(data: str, seconds: int) -> str:
    header, manifest = data.split("manifest-text-v1\n", 1)
    manifest = manifest.rsplit("time=", 1)[0] + f"time={seconds}\n"
    return (
        f"{header.splitlines()[0]}\n"
        f"manifest-sha256 {hashlib.sha256(manifest.encode()).hexdigest()}\n"
        f"manifest-size {len(manifest)}\n"
        f"manifest-text-v1\n{manifest}"
    )


if __name__ == "__main__":
    entry = Path(sys.argv[1])
    entry.write_text(claim_at(entry.read_text(), int(sys.argv[2])))
