from pathlib import Path
import re
import sys

def directory_reads(run: Path, root: Path) -> tuple[int, int]:
    calls = total = 0
    for trace in run.parent.glob(f"{run.name}.trace.*"):
        with trace.open() as log:
            for line in log:
                match = re.search(r"getdents64\(\d+<([^>]+)>.* = (\d+)$", line)
                if match and Path(match[1]).is_relative_to(root):
                    calls += 1
                    total += int(match[2])
    return calls, total


def sweep_line(run: Path) -> str:
    lines = Path(f"{run}.log").read_text().splitlines()
    (line,) = [line for line in lines if line.startswith("holbuild: worker cache sweep (ms):")]
    return line


def resident(line: str) -> dict[str, int]:
    return {name: int(value) for name, value in re.findall(
        r" (\w+)=([0-9]+)", line.split("; resident (apparent bytes):")[1]
    )}


def check_store_only(run: Path, baseline: Path, cache: Path) -> None:
    before, after = sweep_line(baseline), sweep_line(run)
    assert "rewalk=" not in before and "evicted (" not in before, before
    assert "rewalk=" in after and "local_families=" not in after, after
    assert re.search(r"; evicted \(families/apparent bytes\): store=1/\d+;", after), after
    initial, final = resident(before), resident(after)
    assert initial["store"] == 2 * 1024**3 and final["store"] == 0, (initial, final)
    state = (cache / "locks/worker-cache-cap-dedicated-v3.state").read_text().split()
    assert list(map(int, state[4::2])) == [final[name] for name in ("store", "toolchain", "actions", "blobs", "modules")]
    for root, entries in [("actions", "action_entries"), ("blobs", "blob_entries")]:
        assert initial[root] == final[root] > 0, (initial, final)
        assert initial[entries] == final[entries] == len(list((cache / root).iterdir())) > 0
        first_calls, first_bytes = directory_reads(baseline, cache / root)
        sweep_calls, sweep_bytes = directory_reads(run, cache / root)
        print(f"{run.name}: {root} first walk {first_calls} getdents calls, {first_bytes} bytes; "
              f"extra after store eviction {sweep_calls - first_calls} calls, {sweep_bytes - first_bytes} bytes", flush=True)
        assert first_calls > 0 and first_bytes > 0
        assert (sweep_calls, sweep_bytes) == (first_calls, first_bytes), f"{root} was re-listed during store-only eviction"


prefix, path, *paths = sys.argv[1:]
run = Path(prefix).resolve()
if path == "store-only":
    baseline, cache = map(lambda p: Path(p).resolve(), paths)
    check_store_only(run, baseline, cache)
    sys.exit(0)
modules, checkpoints = paths
result = Path(f"{run}.result")
module_store = Path(modules).resolve()
checkpoint_store = Path(checkpoints).resolve()

published = None
module_bytes = checkpoint_bytes = 0
listings = []
writer_root = f'"{module_store.parent.parent}/module-writer-'
writer_links = sha1sum_calls = 0
actions = checkpoint_store.parent / "actions"
seeded_action = f"{actions}/" + "0" * 60
legacy_stamps = f"{checkpoint_store.parent}/action-manifest-stats"
legacy_temp = f"{checkpoint_store.parent}/.action-manifest-stats."
stamp_calls = stamp_renames = stamp_read = stamp_written = unrelated_calls = 0
for trace in run.parent.glob(f"{run.name}.trace.*"):
    with trace.open() as log:
        for line in log:
            timestamp, syscall = line.split(maxsplit=1)
            if path == "manifest-stats":
                if seeded_action in syscall or (syscall.startswith("getdents64(") and f"<{actions}>" in syscall):
                    unrelated_calls += 1
                if "/manifest.stat-v1" in syscall or "/.manifest.stat-v1." in syscall or legacy_stamps in syscall or legacy_temp in syscall:
                    stamp_calls += 1
                    count = re.search(r" = (\d+)$", syscall)
                    if count and syscall.startswith("read("):
                        stamp_read += int(count[1])
                    if count and syscall.startswith("write("):
                        stamp_written += int(count[1])
                    if syscall.startswith(("rename(", "renameat(", "renameat2(")) and syscall.rstrip().endswith('manifest.stat-v1") = 0'):
                        stamp_renames += 1
            if syscall.startswith("getdents64("):
                count = re.search(r" = (\d+)$", syscall)
                if count and f"<{module_store}>" in syscall:
                    module_bytes += int(count[1])
                if count and f"<{checkpoint_store}>" in syscall:
                    checkpoint_bytes += int(count[1])
            elif syscall.startswith(("open(", "openat(", "openat2(")):
                if "O_DIRECTORY" in syscall and f"<{module_store}>" in syscall:
                    listings.append(timestamp)
            elif syscall.startswith(("link(", "linkat(")):
                if writer_root in syscall:
                    writer_links += 1
            elif syscall.startswith('execve("') and '/sha1sum",' in syscall:
                sha1sum_calls += 1
            elif syscall.startswith(("rename(", "renameat(", "renameat2(")):
                if f'"{result}") = 0' in syscall:
                    published = timestamp

if published is None:
    sys.exit(f"{run}: trace did not record result publication")
if path == "manifest-stats":
    print(f"{run.name}: {stamp_calls} stamp syscalls, {stamp_read} bytes read, "
          f"{stamp_written} bytes written, {stamp_renames} stamps published, "
          f"{unrelated_calls} unrelated action syscalls")
    if unrelated_calls or stamp_renames != 1 or stamp_calls > 12 or not (0 < stamp_read < 512 and 0 < stamp_written < 512):
        sys.exit(f"{run}: manifest stat refresh exceeded its bound or did not run")
    sys.exit(0)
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
if path == "prefetch" and (writer_links or sha1sum_calls):
    sys.exit(f"{run}: covered writer made {writer_links} staging links and {sha1sum_calls} sha1sum calls")
