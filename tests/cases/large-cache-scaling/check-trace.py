from pathlib import Path
import re
import sys

tmpdir = Path(sys.argv[1])
size, module_store, checkpoint_store = sys.argv[2:]
failed = False

for path in ("reload", "short", "prefetch"):
    run = f"{path}-{size}"
    result = tmpdir / f"{run}.result"
    published = None
    module_bytes = checkpoint_bytes = 0
    listings = []
    for trace in tmpdir.glob(f"{run}.trace.*"):
        with trace.open() as log:
            for line in log:
                timestamp, syscall = line.split(maxsplit=1)
                if syscall.startswith("getdents64("):
                    count = re.search(r" = (\d+)$", syscall)
                    if count and f"<{module_store}>" in syscall:
                        module_bytes += int(count[1])
                    if count and f"<{checkpoint_store}>" in syscall:
                        checkpoint_bytes += int(count[1])
                elif syscall.startswith(("open(", "openat(", "openat2(")):
                    if "O_DIRECTORY" in syscall and f"<{module_store}>" in syscall:
                        listings.append(timestamp)
                elif syscall.startswith(("rename(", "renameat(", "renameat2(")):
                    if f'"{result}") = 0' in syscall:
                        published = timestamp

    if published is None:
        sys.exit(f"{run}: trace did not record result publication")
    before = sum(time <= published for time in listings)
    after = len(listings) - before
    log = (tmpdir / f"{run}.log").read_text()
    writer = re.search(r"modules_writer=\S+", log)
    if not writer:
        sys.exit(f"{run}: worker log has no module-writer outcome")
    print(f"{run}: {writer[0]}, module listings {before} before result, {after} after, "
          f"{module_bytes} module-store bytes, {checkpoint_bytes} checkpoint-store bytes")

    failed |= checkpoint_bytes != 0
    failed |= path == "short" and module_bytes != 0
    failed |= path == "prefetch" and (before > 2 or after > 1)

if failed:
    sys.exit("large-cache directory scan exceeded its bound")
