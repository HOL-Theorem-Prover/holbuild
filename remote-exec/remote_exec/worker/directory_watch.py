import ctypes
import os
import sys
from collections.abc import Callable, Iterator
from typing import cast

__all__ = ["DirectoryWatch", "IN_CREATE", "IN_MOVED_TO", "IN_MOVE_SELF"]

IN_CREATE, IN_MOVED_TO, IN_MOVE_SELF = 0x100, 0x80, 0x800
_WATCH_LOST = IN_MOVE_SELF | 0x2000 | 0x4000 | 0x8000  # IN_UNMOUNT, IN_Q_OVERFLOW, IN_IGNORED


class DirectoryWatch:
    def __init__(self, directory: str, mask: int) -> None:
        libc = ctypes.CDLL(None, use_errno=True)
        init = cast(Callable[[int], int], libc["inotify_init1"])
        add = cast(Callable[[int, bytes, int], int], libc["inotify_add_watch"])
        fd = init(os.O_NONBLOCK | os.O_CLOEXEC)
        if fd < 0:
            raise OSError(ctypes.get_errno(), "inotify_init1")
        if add(fd, os.fsencode(directory), mask) < 0:
            error = ctypes.get_errno()
            os.close(fd)
            raise OSError(error, "inotify_add_watch", directory)
        self.fd = fd

    def close(self) -> None:
        os.close(self.fd)

    def read(self) -> Iterator[bytes]:
        try:
            while data := os.read(self.fd, 4096):
                yield data
        except BlockingIOError:
            return

    def names(self) -> Iterator[str]:
        for data in self.read():
            offset = 0
            while offset < len(data):
                # struct inotify_event contains wd, mask, cookie and name length.
                mask = int.from_bytes(data[offset + 4 : offset + 8], sys.byteorder)
                size = int.from_bytes(data[offset + 12 : offset + 16], sys.byteorder)
                start = offset + 16
                offset = start + size
                if mask & _WATCH_LOST:
                    raise OSError("inotify lost directory events")
                yield os.fsdecode(data[start:offset].rstrip(b"\0"))
