"""Memory readings used by the check worker admission rule."""

from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Literal

__all__ = [
    "DEFAULT_CHARGE_MIB",
    "MEMORY_FLOOR",
    "MEMORY_WINDOW",
    "STARTUP_SECONDS",
    "MemoryDecision",
    "MemoryReading",
    "StartMemory",
    "StartSample",
    "memory_gate",
    "start_memory_decision",
]

# Keep the worker's values aligned with the HOL action memory reservation.
DEFAULT_CHARGE_MIB = 3072
STARTUP_SECONDS = 30
MEMORY_WINDOW = timedelta(seconds=STARTUP_SECONDS)
START_CHARGE = DEFAULT_CHARGE_MIB << 20
MEMORY_FLOOR = 6144 << 20
MemoryDecision = Literal["pass", "under_floor", "starting_charges", "no_evidence"]


@dataclass(frozen=True)
class MemoryReading:
    read_at: datetime
    available: int


@dataclass(frozen=True)
class StartMemory:
    mem_available: int
    age_seconds: float


@dataclass(frozen=True)
class StartSample:
    available: int
    monotonic_at: float

    def report(self, record: str, now: float) -> str:
        return record.rstrip("\n") + f"\nstart-memory={self.available},{now - self.monotonic_at:.6f}\n"


def memory_gate(at: datetime, reading: MemoryReading | None, recent_starts: int) -> MemoryDecision:
    if reading is None or not at - MEMORY_WINDOW <= reading.read_at <= at:
        return "no_evidence"
    return start_memory_decision(reading.available, recent_starts * START_CHARGE)


def start_memory_decision(available: int | None, starting_bytes: int) -> MemoryDecision:
    if available is None:
        return "no_evidence"
    if available < MEMORY_FLOOR:
        return "under_floor"
    return "starting_charges" if available - starting_bytes < MEMORY_FLOOR else "pass"
