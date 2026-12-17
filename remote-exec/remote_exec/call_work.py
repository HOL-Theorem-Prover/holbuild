"""Call lease data shared by the coordinator and the standalone worker."""

from dataclasses import dataclass
from enum import StrEnum
from typing import Literal
from uuid import UUID

from .formats import SHA256, FormatError

__all__ = ["CallClaim", "EditDecline", "FinishOutcome", "FrameKind", "JsonValue"]

type FinishOutcome = Literal[
    "done", "failed", "cancelled", "stale_handle", "unavailable", "memory_refused", "edit_declined"
]
type FrameKind = Literal["candidate", "checked", "saved", "replay-us", "refused", "edit-result"]
type JsonValue = dict[str, JsonValue] | list[JsonValue] | str | int | float | bool | None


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
                try:
                    checkout = body["checkout"]
                except KeyError:
                    checkout = None
                if checkout is not None and not isinstance(checkout, str):
                    raise FormatError("invalid checkout in call claim")
                match body:
                    case {"previous_source": str(previous)} if SHA256.fullmatch(previous):
                        previous_source = previous
                    case {"previous_source": None}:
                        previous_source = None
                    case _ if "previous_source" not in body:
                        previous_source = None
                    case _:
                        raise FormatError("invalid previous source in call claim")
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
                    checkout,
                    previous_source,
                )
            case _:
                raise FormatError("invalid call claim")
