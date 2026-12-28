"""Call lease data shared by the coordinator and the standalone worker."""

from dataclasses import dataclass, field
from datetime import datetime
from enum import StrEnum
from math import isfinite
from typing import Literal
from uuid import UUID

from .formats import SHA256, FormatError

__all__ = [
    "CALL_DETAIL_LIMIT",
    "CallClaim",
    "ClaimTrace",
    "EditDecline",
    "FinishOutcome",
    "FrameKind",
    "JsonValue",
    "PreparationReceipt",
    "PreparationState",
    "PreparationUpdate",
    "PreparedState",
    "theory_key",
]

CALL_DETAIL_LIMIT = 8192

type FinishOutcome = Literal["done", "failed", "cancelled", "stale_handle", "unavailable", "memory_refused"]
type FrameKind = Literal[
    "candidate",
    "checked",
    "saved",
    "replay-us",
    "refused",
    "edit-result",
    "edit-failure",
    "edit-point-ready",
    "edit-build",
    "edit-publication",
    "edit-probes-ready",
]
type JsonValue = dict[str, JsonValue] | list[JsonValue] | str | int | float | bool | None


type PreparationState = Literal["none", "queued", "running", "finished", "stopped"]


def theory_key(theory: str, checkout: str | None) -> str:
    return theory if checkout is None else f"{theory} {checkout}"


@dataclass(frozen=True)
class PreparedState:
    file: str
    host: str
    bytes: int
    state: str


@dataclass(frozen=True)
class PreparationReceipt:
    state: PreparationState
    worker_seconds: float = 0.0
    retained: list[PreparedState] = field(default_factory=list)
    reason: str | None = None

    def __post_init__(self) -> None:
        if not isfinite(self.worker_seconds) or self.worker_seconds < 0:
            raise ValueError("preparation worker_seconds must be finite and non-negative")


@dataclass(frozen=True)
class PreparationUpdate:
    preparation: PreparationReceipt
    expires_us: int | None = None
    deadline_us: int | None = None


@dataclass(frozen=True, slots=True, kw_only=True)
class ClaimTrace:
    request: str
    ready_us: int | None
    leased_us: int
    file: str | None
    recheck: bool
    created_us: int | None = None

    @classmethod
    def observe(
        cls,
        request: str,
        ready: datetime | None,
        leased: datetime,
        file: str | None,
        *,
        recheck: bool,
        created: datetime | None = None,
    ) -> "ClaimTrace":
        return cls(
            request=request,
            ready_us=None if ready is None else round(ready.timestamp() * 1_000_000),
            leased_us=round(leased.timestamp() * 1_000_000),
            file=file,
            recheck=recheck,
            created_us=None if created is None else round(created.timestamp() * 1_000_000),
        )

    @classmethod
    def from_wire(cls, response: dict[str, JsonValue]) -> "ClaimTrace | None":
        match response.get("trace"):
            case None:
                return None
            case {
                "request": str(request),
                "ready_us": (int() | None) as ready,
                "leased_us": int(leased),
                "file": (str() | None) as file,
                "recheck": bool(recheck),
            } as trace if (ready is None or type(ready) is int) and type(leased) is int:
                match trace:
                    case {"created_us": created} if created is None or type(created) is int:
                        pass
                    case _ if "created_us" not in trace:
                        created = None
                    case _:
                        raise FormatError("invalid claim creation time")
                return cls(
                    request=request, ready_us=ready, leased_us=leased, file=file, recheck=recheck, created_us=created
                )
            case _:
                raise FormatError("invalid claim trace")


class EditDecline(StrEnum):
    STALE_SEED = "stale_seed"
    WRONG_CHECKOUT = "wrong_checkout"
    INELIGIBLE_SEED = "ineligible_seed"
    SOURCE_UNAVAILABLE = "source_unavailable"
    ANALYSIS_FAILED = "analysis_failed"
    DEPENDENCIES_CHANGED = "dependencies_changed"
    CONE_MISSING = "cone_missing"
    CONE_CHANGED = "cone_changed"
    PARENT_CHANGED = "parent_changed"
    BUILD_IN_FLIGHT = "build_in_flight"


@dataclass(frozen=True, slots=True)
class CallClaim:
    call_id: UUID
    attempt_token: UUID
    source_attempt: UUID
    source_spec_sha256: str
    request: str
    lease_s: int
    off_host: bool
    max_heap_mb: int | None = None
    wall_s: int | None = None
    checkout: str | None = None
    previous_source: str | None = None
    local_spec: bool = False
    trace: ClaimTrace | None = None
    goal_differences: bool = field(default=False, kw_only=True)

    def edit_deadline_us(self, received_us: int) -> int | None:
        if self.previous_source is None or self.wall_s is None:
            return None
        submitted = received_us
        if (trace := self.trace) is not None:
            if trace.created_us is not None:
                submitted = trace.created_us
            elif trace.ready_us is not None:
                submitted = trace.ready_us
        return submitted + self.wall_s * 1_000_000

    @classmethod
    def from_wire(cls, body: JsonValue) -> "CallClaim":
        match body:
            case {
                "call_id": str(call_id),
                "attempt_token": str(attempt),
                "source_attempt": str(source),
                "source_spec_sha256": str(spec),
                "request": str(request),
                "lease_s": int(lease),
                "off_host": bool(off_host),
            } if type(lease) is int and lease > 0 and SHA256.fullmatch(spec):
                match body:
                    case {"max_heap_mb": None}:
                        heap = None
                    case {"max_heap_mb": int(value)} if type(value) is int and value > 0:
                        heap = value
                    case _ if "max_heap_mb" not in body:
                        heap = None
                    case _:
                        raise FormatError("invalid heap cap in call claim")
                match body:
                    case {"wall_s": int(value)} if type(value) is int and value > 0:
                        wall = value
                    case {"wall_s": None}:
                        wall = None
                    case _ if "wall_s" not in body:
                        wall = None
                    case _:
                        raise FormatError("invalid wall limit in call claim")
                match body:
                    case {"goal_differences": bool(goal_differences)}:
                        pass
                    case _ if "goal_differences" not in body:
                        goal_differences = False
                    case _:
                        raise FormatError("invalid goal differences flag in call claim")
                return cls(
                    UUID(call_id),
                    UUID(attempt),
                    UUID(source),
                    spec,
                    request,
                    lease,
                    off_host,
                    heap,
                    wall,
                    _checkout(body),
                    _previous_source(body),
                    _local_spec(body),
                    ClaimTrace.from_wire(body),
                    goal_differences=goal_differences,
                )
            case _:
                raise FormatError("invalid call claim")


def _checkout(body: dict[str, JsonValue]) -> str | None:
    match body:
        case {"checkout": str(checkout)}:
            return checkout
        case {"checkout": None}:
            return None
        case _ if "checkout" not in body:
            return None
        case _:
            raise FormatError("invalid checkout in call claim")


def _previous_source(body: dict[str, JsonValue]) -> str | None:
    match body:
        case {"previous_source": str(previous)} if SHA256.fullmatch(previous):
            return previous
        case {"previous_source": None}:
            return None
        case _ if "previous_source" not in body:
            return None
        case _:
            raise FormatError("invalid previous source in call claim")


def _local_spec(body: dict[str, JsonValue]) -> bool:
    match body:
        case {"local_spec": bool(local_spec)}:
            return local_spec
        case _ if "local_spec" not in body:
            return False
        case _:
            raise FormatError("invalid local spec flag in call claim")
