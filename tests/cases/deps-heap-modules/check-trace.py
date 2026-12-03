from pathlib import Path
import re
import sys

prefix, path, modules, checkpoints = sys.argv[1:]
run = Path(prefix).resolve()
result = Path(f"{run}.result")
module_store = Path(modules).resolve()
checkpoint_store = Path(checkpoints).resolve()

published = None
module_bytes = checkpoint_bytes = 0
listings = []
for trace in run.parent.glob(f"{run.name}.trace.*"):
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
log = Path(f"{run}.log").read_text()
writer = re.search(r"modules_writer=\S+", log)
if not writer:
    sys.exit(f"{run}: worker log has no module-writer outcome")
print(f"{run.name}: {writer[0]}, module listings {before} before result, {after} after, "
      f"{module_bytes} module-store bytes, {checkpoint_bytes} checkpoint-store bytes")

if (checkpoint_bytes != 0
        or (path == "short" and module_bytes != 0)
        or (path == "prefetch" and (before > 2 or after > 1))):
    sys.exit("large-cache directory scan exceeded its bound")
