from pathlib import Path


def has_open(pid: int, path: Path) -> bool:
    """Whether the process has PATH, a resolved one, open."""
    try:
        return any(fd.resolve() == path for fd in Path(f"/proc/{pid}/fd").iterdir())
    except FileNotFoundError:  # it closed a file meanwhile
        return False
