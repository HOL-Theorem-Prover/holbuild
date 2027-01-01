"""Wire types for remote proof calls."""

from base64 import b64decode
from binascii import unhexlify
from datetime import datetime
from functools import partial
from hashlib import sha256
from operator import is_
from typing import Annotated, Literal
from uuid import UUID

from pydantic import Base64Encoder, BaseModel, EncodedBytes, Field, PrivateAttr, model_validator

from remote_exec.call_work import (
    CALL_DETAIL_LIMIT,
    EditDecline,
    FinishOutcome,
    FrameKind,
    PreparationReceipt,
    PreparationUpdate,
)
from remote_exec.formats import MAX_PG_INT, SHA256, RunOutput, TheoryOutputs

__all__ = [
    "BatchState",
    "CallError",
    "CallFinish",
    "CallFrame",
    "CallHeartbeat",
    "CallId",
    "CallPhaseMilliseconds",
    "CallRequest",
    "CallTail",
    "Collected",
    "Cursor",
    "CursorAck",
    "Digest",
    "EditRequest",
    "EditBuild",
    "EditCallReceipt",
    "CallReceiptAttempt",
    "EditClaimCommitTiming",
    "EditClaimTiming",
    "EditPointReady",
    "EditPublication",
    "EditResult",
    "EditStatistics",
    "FollowFrame",
    "Outcome",
    "PinQuery",
    "PinRelease",
    "SavedStateId",
    "TheoryNotStored",
    "TheoryReady",
]

type Cursor = Annotated[int, Field(ge=0, le=2**63 - 1)]
type Digest = Annotated[str, Field(pattern=f"^{SHA256.pattern}$")]
type SavedStateId = Annotated[str, Field(pattern=rf"^{SHA256.pattern}(\.{SHA256.pattern})?$")]
type Outcome = Literal["on_host", "off_host", "replayed", "stale_handle", "unavailable", "failed", "cancelled"]
type BatchState = Literal["running", "done", "failed", "cancelled"]

_HEADER = "holbuild-call-request-v1"
_EDIT_HEADER = "holbuild-edit-check-v1"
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
    kind: str = ""

    @property
    def scan_point(self) -> bool:
        return self.kind == "scan-failed"

    @property
    def reference(self) -> str | None:
        return f"{self.point}.{self.gen}" if self.state == "saved" else None

    @model_validator(mode="after")
    def saved_has_generation(self) -> "_Handle":
        if (self.state == "saved" and not self.gen) or (self.scan_point and self.state != "saved"):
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
        if self.scan_point:
            prefix = "probe-scan-"
            return (
                super().matches(source, deps)
                and self.family.startswith(prefix)
                and SHA256.fullmatch(self.family[len(prefix) :]) is not None
            )
        family = f"holbuild-probe-points-v1\ndeps={deps}\nfile={source}\nruntime={self.runtime}\n"
        return super().matches(source, deps) and self.family == "probe-" + sha256(family.encode()).hexdigest()


_FileName = Annotated[str, Field(pattern=r"^[^/\s]+$")]


type _FileKind = Literal["module", "read-only", "data"]
_PRODUCER_KINDS: dict[str, _FileKind] = {
    "producer-module": "module",
    "producer-read-only": "read-only",
    "producer-data": "data",
}


class _Blob(BaseModel):
    sha256: Digest
    name: _FileName


class _ProducerFile(BaseModel):
    output: RunOutput
    name: _FileName
    line: int
    kind: _FileKind

    @classmethod
    def parse(cls, line: int, kind: _FileKind, value: str) -> "_ProducerFile":
        run, output, name = value.split()
        return cls(
            output=RunOutput(run, output),
            name=name,
            line=line,
            kind=kind,
        )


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
    checkout: Digest | None = None
    cores: _Natural = 1
    wall: _Natural | None = None
    producers: list[_ProducerFile]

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
    names = {".", ".."}
    producers: list[_ProducerFile] = []
    for index, line in enumerate(lines, start=1):
        key, value = line.split("=", 1)
        if key in _PRODUCER_KINDS:
            producer = _ProducerFile.parse(index, _PRODUCER_KINDS[key], value)
            producers.append(producer)
            name = producer.name
        elif key in _PRODUCER_KINDS.values():
            digest, name = value.split()
            _Blob(sha256=digest, name=name)
        elif key == "load":
            continue
        elif key == "location" or key not in scalars:
            scalars.setdefault(key, value)
            continue
        else:
            raise ValueError("duplicate field")
        if name in names:
            raise ValueError("duplicate call file name")
        names.add(name)
    return _Fields.model_validate(dict(scalars, producers=producers))


class CallRequest(BaseModel):
    invocation: Annotated[str, Field(min_length=1, max_length=256)]
    identity: _Identity
    source: Digest
    deps: Digest
    text: str
    wall_s: _Natural | None
    checkout: Digest | None
    producers: list[_ProducerFile]

    def producer_inputs(self) -> list[RunOutput]:
        return [producer.output for producer in self.producers]

    def resolved_text(self, hashes: list[str]) -> str:
        lines = self.text.rstrip("\n").split("\n")
        for producer, digest in zip(self.producers, hashes, strict=True):
            lines[producer.line] = f"{producer.kind}={digest} {producer.name}"
        return "\n".join(lines) + "\n"

    def worker_text(self) -> str:
        if self.checkout is None:
            return self.text
        return "\n".join(line for line in self.text.split("\n") if not line.startswith("checkout="))

    @property
    def attempt(self) -> UUID:
        return self.identity.attempt

    @property
    def scan_point(self) -> bool:
        return isinstance(self.identity, _Handle) and self.identity.scan_point

    @property
    def saved(self) -> _Handle | None:
        if isinstance(self.identity, _Handle) and self.identity.state == "saved":
            return self.identity
        return None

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
                checkout=fields.checkout,
                producers=fields.producers,
            )
        except ValueError as error:
            raise CallError("invalid_call_request", 422) from error


class _EditFields(BaseModel, extra="forbid"):
    invocation: Annotated[str, Field(min_length=1, max_length=256)]
    theory: Annotated[str, Field(pattern=r"^[^\s:]+:[^\s:]+$")]
    action: Digest
    attempt: UUID
    host: Annotated[str, Field(pattern=r"^[^\s]+$", max_length=256)] | None = None
    checkout: Digest
    record: Digest
    file: Digest
    source: str
    prepare: Literal["true", "false"]
    goal_differences: Literal["true", "false"] = "false"
    scan_failures: Annotated[float, Field(ge=0, allow_inf_nan=False)] | None = None


class EditRequest(_EditFields):
    text: str
    wall_s: _Natural | None = None

    @classmethod
    def parse(cls, text: str) -> "EditRequest":
        header, *lines = text.removesuffix("\n").split("\n")
        if header != _EDIT_HEADER:
            raise CallError("unsupported_call_request", 422)
        try:
            fields: dict[str, str] = {}
            for line in lines:
                key, value = line.split("=", 1)
                if key in fields:
                    raise ValueError("duplicate field")
                fields[key] = value
            request = cls.model_validate(dict(fields, text=text))
            if sha256(unhexlify(request.source)).hexdigest() != request.file:
                raise ValueError("source hash does not match")
            return request
        except ValueError as error:
            raise CallError("invalid_edit_request", 422) from error

    def producer_inputs(self) -> list[RunOutput]:
        return []

    def worker_text(self) -> str:
        if self.scan_failures is None:
            return self.text
        return "\n".join(
            f"scan_failures={self.scan_failures}" if line.startswith("scan_failures=") else line
            for line in self.text.split("\n")
        )


class EditStatistics(BaseModel):
    phases_ms: dict[str, Annotated[int, Field(ge=0)]]
    executions: Annotated[int, Field(ge=0)]


class EditResult(BaseModel):
    verdict: Literal["passed", "failed", "declined"]
    reason: EditDecline | None = None
    file: Digest
    record: Digest
    action: Digest | None = None
    prepare: bool
    used_state: SavedStateId | None = None
    detail: str
    execution_rows: str
    statistics: EditStatistics
    handles: list[str] | None = None
    goal_log: str | None = None
    _point: _Identity | None = PrivateAttr(default=None)

    @property
    def proof_deps(self) -> str | None:
        return None if self._point is None else self._point.deps

    @property
    def handle_lease(self) -> UUID | None:
        return None if self._point is None else self._point.attempt

    @model_validator(mode="after")
    def decision(self) -> "EditResult":
        if self.verdict == "declined":
            if self.reason is None:
                raise ValueError("a declined edit check requires a reason")
        elif self.action is None or self.reason is not None:
            raise ValueError("an edit verdict requires its action key")
        self._validate_evidence()
        return self

    def _validate_evidence(self) -> None:
        if self.verdict != "failed" and (self.handles is not None or self.goal_log is not None):
            raise ValueError("only a failed edit verdict carries probe evidence")
        for line in self.handles or ():
            try:
                handle = _Handle.parse(line)
            except CallError as error:
                raise ValueError("invalid failed edit handle") from error
            if not handle.matches(self.file, handle.deps) or handle.action != self.action:
                raise ValueError("failed edit handle does not match the verdict")
            if self._point is not None and (handle.deps, handle.attempt) != (self._point.deps, self._point.attempt):
                raise ValueError("failed edit handles disagree on dependencies or lease")
            self._point = handle


class EditPointReady(BaseModel):
    failure_index: Annotated[int, Field(ge=0)]
    handle: str
    local_spec: bool = False

    def point(self) -> _Handle:
        return _Handle.parse(self.handle)


class EditBuild(BaseModel):
    input_key: Digest
    spec_sha256: Digest


class _Publication(BaseModel):
    action: Digest
    phases_ms: dict[str, Annotated[int, Field(ge=0)]]


class TheoryReady(_Publication):
    status: Literal["ready"] = "ready"
    outputs: TheoryOutputs
    log: Digest
    proof_attempt: Annotated[str, Field(pattern=r"^[0-9A-F]{16}$")]
    proof_deps: Digest
    heap_key: Digest | None = None
    toolchain_exact: Digest | None = Field(default=None, exclude_if=partial(is_, None))


class TheoryNotStored(_Publication):
    status: Literal["not_stored"] = "not_stored"
    error: str


type EditPublication = Annotated[TheoryReady | TheoryNotStored, Field(discriminator="status")]


type _Milliseconds = Annotated[int, Field(ge=0)]


class SubmitTiming(BaseModel):
    """Where the coordinator spent a new call's submission; the rest of the request is network."""

    turn_ms: _Milliseconds
    write_ms: _Milliseconds
    commit_ms: _Milliseconds
    producers_ms: _Milliseconds


class CallId(BaseModel):
    call_id: UUID
    timing: SubmitTiming | None = Field(default=None, exclude_if=partial(is_, None))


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
    verdict_sent_unix_us: int | None = None


type CallPhaseMilliseconds = Annotated[
    dict[Annotated[str, Field(pattern=r"^call-[a-z-]+$", max_length=64)], Annotated[int, Field(ge=0)]],
    Field(max_length=32),
]


class CallTail(CursorAck):
    type: Literal["tail"] = "tail"
    state: BatchState
    outcome: Outcome | Literal["edit_declined"] | None = None
    off_host: bool = False
    collected: bool = False
    publication: EditPublication | None = None
    ready_at: datetime | None = None
    saver_hold_end_at: datetime | None = None
    saver_released_at: datetime | None = None
    phase_ms: CallPhaseMilliseconds | None = None
    detail: str | None = None


type _Microseconds = Annotated[int, Field(ge=0)]


class EditClaimCommitTiming(BaseModel):
    control_write_us: _Microseconds
    claim_response_us: _Microseconds
    commit_us: _Microseconds
    total_us: _Microseconds


class EditClaimTiming(BaseModel):
    scan_checkout_us: _Microseconds
    scan_us: _Microseconds
    non_winning_us: _Microseconds
    turn_wait_us: _Microseconds
    grant_checkout_us: _Microseconds
    begin_and_lock_us: _Microseconds
    grant_us: _Microseconds
    commit: EditClaimCommitTiming | None = Field(default=None, exclude_if=partial(is_, None))


class CallReceiptAttempt(BaseModel):
    attempt_token: UUID
    host: str | None
    outcome: str
    leased_seconds: float
    claim_timing: EditClaimTiming | None = Field(default=None, exclude_if=partial(is_, None))


class EditCallReceipt(BaseModel):
    call_id: UUID
    state: Literal["done", "failed", "cancelled"]
    outcome: Outcome | Literal["edit_declined"] | None
    verdict: Literal["passed", "failed", "declined"] | None
    input_key: Digest | None
    spec_sha256: Digest | None
    target_host: str | None
    answering_host: str | None
    outputs: TheoryOutputs | None
    attempts: list[CallReceiptAttempt]
    preparation: PreparationReceipt
    used_state: SavedStateId | None = None
    replay_seconds: float = 0.0
    resumed_host: str | None = None
    ready_at: datetime
    saver_hold_end_at: datetime | None = None
    saver_released_at: datetime | None = None
    detail: str | None = None


class Collected(CursorAck):
    collected: bool


class CallFinish(BaseModel):
    outcome: FinishOutcome
    replayed: bool = False
    saved: bool = False
    phase_ms: CallPhaseMilliseconds | None = None
    preparation: PreparationUpdate | None = None
    detail: Annotated[str, Field(max_length=CALL_DETAIL_LIMIT, pattern=r"^[^\x00]*$")] | None = None

    @model_validator(mode="after")
    def validate_finish(self) -> "CallFinish":
        if self.saved and not self.replayed:
            raise ValueError("only a replay can save a state")
        if self.detail is not None and self.outcome not in {"failed", "unavailable"}:
            raise ValueError("only failed and unavailable outcomes can carry a failure diagnostic")
        return self


class PinQuery(BaseModel):
    call_ids: Annotated[list[UUID], Field(max_length=4096)]


class PinRelease(BaseModel):
    release: list[UUID]
