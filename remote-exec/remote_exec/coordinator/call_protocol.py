"""Wire types for remote proof calls."""

from base64 import b64decode
from hashlib import sha256
from typing import Annotated, Literal
from uuid import UUID

from pydantic import Base64Encoder, BaseModel, EncodedBytes, Field, model_validator

from remote_exec.call_work import FinishOutcome, FrameKind
from remote_exec.formats import MAX_PG_INT, SHA256

__all__ = [
    "BatchState",
    "CallError",
    "CallFinish",
    "CallFrame",
    "CallHeartbeat",
    "CallId",
    "CallRequest",
    "CallTail",
    "Collected",
    "Cursor",
    "CursorAck",
    "FollowFrame",
    "Outcome",
    "PinQuery",
    "PinRelease",
]

type Cursor = Annotated[int, Field(ge=0, le=2**63 - 1)]
type Digest = Annotated[str, Field(pattern=f"^{SHA256.pattern}$")]
type Outcome = Literal["on_host", "off_host", "replayed", "stale_handle", "unavailable", "failed", "cancelled"]
type BatchState = Literal["running", "done", "failed", "cancelled"]

_HEADER = "holbuild-call-request-v1"
type _Natural = Annotated[int, Field(gt=0, le=MAX_PG_INT)]


class CallError(Exception):
    def __init__(self, code: str, status: int) -> None:
        super().__init__(code)
        self.status = status


class _Identity(BaseModel):
    file: Digest
    deps: Digest
    action: Digest
    attempt: UUID

    def matches(self, source: str, deps: str) -> bool:
        return self.file == source and self.deps == deps


class _Handle(_Identity):
    attempt: UUID = Field(validation_alias="lease")
    family: str
    runtime: Digest
    point: Digest
    gen: Digest | Literal[""] = ""
    state: Literal["saved", "none"]

    @model_validator(mode="after")
    def saved_has_generation(self) -> "_Handle":
        if self.state == "saved" and not self.gen:
            raise ValueError("saved point has no generation")
        return self

    @classmethod
    def parse(cls, line: str) -> "_Handle":
        prefix, *fields = line.split("\t")
        if prefix != "holbuild probe-point":
            raise CallError("invalid_handle", 422)
        fields_by_name = dict(field.split("=", 1) for field in fields)
        if "lease" not in fields_by_name:
            raise CallError("stale_handle", 409)
        return cls.model_validate(fields_by_name)

    def matches(self, source: str, deps: str) -> bool:
        family = f"holbuild-probe-points-v1\ndeps={deps}\nfile={source}\nruntime={self.runtime}\n"
        return super().matches(source, deps) and self.family == "probe-" + sha256(family.encode()).hexdigest()


class _Blob(BaseModel):
    sha256: Digest
    name: Annotated[str, Field(pattern=r"^[^/\s]+$")]


class _ProducedBlob(BaseModel):
    producer: Digest
    output: Annotated[str, Field(min_length=1)]
    name: Annotated[str, Field(pattern=r"^[^/\s]+$")]


class _Fields(BaseModel):
    invocation: Annotated[str, Field(min_length=1, max_length=256)]
    handle: str | None = None
    location: str | None = None
    action: Digest | None = None
    attempt: UUID | None = None
    checked_file: Digest | None = Field(default=None, alias="checked-file")
    checked_deps: Digest | None = Field(default=None, alias="checked-deps")
    file: Digest
    deps: Digest
    entry: Annotated[str, Field(pattern=r"^(?:[A-Za-z][A-Za-z0-9_']*\.)+[A-Za-z][A-Za-z0-9_']*$")]
    arguments: Digest
    cores: _Natural = 1
    wall: _Natural | None = None

    def point(self) -> _Identity:
        if self.handle is not None and self.location is None:
            return _Handle.parse(self.handle)
        if self.location and self.handle is None:
            return _Identity.model_validate(
                dict(
                    file=self.checked_file,
                    deps=self.checked_deps,
                    attempt=self.attempt,
                    action=self.action,
                )
            )
        raise ValueError("exactly one point selector is required")


def _request_fields(lines: list[str]) -> _Fields:
    scalars: dict[str, str] = {}
    for line in lines:
        key, value = line.split("=", 1)
        if key in {"module", "data"}:
            digest, name = value.split()
            _Blob(sha256=digest, name=name)
        elif key in {"producer-module", "producer-data"}:
            producer, output, name = value.split()
            _ProducedBlob(producer=producer, output=output, name=name)
        elif key == "location":
            scalars.setdefault(key, value)
        elif key != "load":
            if key in scalars:
                raise ValueError("duplicate field")
            scalars[key] = value
    return _Fields.model_validate(scalars)


class CallRequest(BaseModel):
    invocation: Annotated[str, Field(min_length=1, max_length=256)]
    identity: _Identity
    source: Digest
    deps: Digest
    text: str
    wall_s: _Natural | None

    def validate_identity(self) -> None:
        if not self.identity.matches(self.source, self.deps):
            raise CallError("stale_handle", 409)

    @classmethod
    def parse(cls, text: str) -> "CallRequest":
        header, *lines = text.rstrip("\n").split("\n")
        if header != _HEADER:
            raise CallError("unsupported_call_request", 422)
        try:
            fields = _request_fields(lines)
            return cls(
                invocation=fields.invocation,
                identity=fields.point(),
                source=fields.file,
                deps=fields.deps,
                text=text,
                wall_s=fields.wall,
            )
        except ValueError as error:
            raise CallError("invalid_call_request", 422) from error


class CallId(BaseModel):
    call_id: UUID


class CallHeartbeat(BaseModel):
    lease_s: int
    stop: bool


class _FrameEncoding(Base64Encoder):
    @classmethod
    def decode(cls, data: bytes) -> bytes:
        return b64decode(data, validate=True)


class CallFrame(BaseModel):
    kind: FrameKind
    content: Annotated[bytes, EncodedBytes(encoder=_FrameEncoding)]


class CursorAck(BaseModel):
    cursor: Cursor


class FollowFrame(CursorAck):
    type: Literal["frame"] = "frame"
    attempt_token: UUID
    seq: int
    frame: CallFrame


class CallTail(CursorAck):
    type: Literal["tail"] = "tail"
    state: BatchState
    outcome: Outcome | None = None
    off_host: bool = False
    collected: bool = False


class Collected(CursorAck):
    collected: bool


class CallFinish(BaseModel):
    outcome: FinishOutcome
    replayed: bool = False
    saved: bool = False

    @model_validator(mode="after")
    def save_requires_replay(self) -> "CallFinish":
        if self.saved and not self.replayed:
            raise ValueError("only a replay can save a state")
        return self


class PinQuery(BaseModel):
    call_ids: Annotated[list[UUID], Field(max_length=4096)]


class PinRelease(BaseModel):
    release: list[UUID]
