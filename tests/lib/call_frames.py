from collections.abc import Iterator
from typing import BinaryIO


def point_fields(point: str) -> dict[str, str]:
    return dict(field.split("=", 1) for field in point.split("\t")[1:])


def iter_frames(stream: BinaryIO, *, partial: bool = False) -> Iterator[tuple[str, str]]:
    while line := stream.readline():
        if not line.endswith(b"\n") and partial:
            break
        tag, length = line.split()
        size = int(length)
        payload = stream.read(size)
        if len(payload) != size and partial:
            break
        assert len(payload) == size, (tag, length, payload)
        yield tag.decode(), payload.decode()


def read_frames(stream: BinaryIO, *, partial: bool = False) -> list[tuple[str, str]]:
    return list(iter_frames(stream, partial=partial))
