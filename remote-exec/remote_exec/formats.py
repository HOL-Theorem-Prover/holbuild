"""Remote execution formats and shared wire constants."""

import graphlib
import hashlib
import json
import re
from dataclasses import dataclass, field
from typing import Literal, cast, get_args

from remote_exec.memory_shadow import StartMemory

__all__ = [
    "AheadParent",
    "Batch",
    "DepsHeapReport",
    "DISK_FLOOR",
    "FormatError",
    "InlineBlob",
    "MAX_HOST_RANK",
    "MAX_PG_INT",
    "PHASE_FIELDS",
    "POST_RESULT_SECONDS",
    "PROCESS_STOP_GRACE_SECONDS",
    "ProofSource",
    "Result",
    "RunOutput",
    "ScanLog",
    "SHA256",
    "TheoryOutputs",
    "WorkerKind",
    "action_cache_key",
    "parse_batch",
    "parse_deps_heap_report",
    "parse_result",
    "sanitize_detail",
]


def action_cache_key(input_key: str) -> str:
    return hashlib.sha256(f"holbuild-remote-ac-v1\n{input_key}\n".encode()).hexdigest()


WorkerKind = Literal["ordinary", "check"]
# Where the HOL run an action last started got its dependencies.
DepsHeap = Literal["remote", "staged", "local", "cold", "unknown"]

_OUTPUT_NAME = re.compile(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*")
SHA256 = re.compile(r"[0-9a-f]{64}")
INLINE_MAX_BYTES = 64 * 1024
INLINE_MAX_BLOBS = 4
# A file of at most INLINE_MAX_BYTES carried in a message, as lowercase hex.
_INLINE_HEX = re.compile(rf"(?:[0-9a-f]{{2}}){{0,{INLINE_MAX_BYTES}}}")
THEORY = re.compile(r"[^\s:]+:\S+")
PHASE = re.compile(r"[a-z]+")
DEPS_HEAP = re.compile("|".join(get_args(DepsHeap)))
MEMORY_CAUSE = re.compile(r"[a-z][a-z-]{0,31}")
DETAIL_MAX = 500
MAX_HOST_RANK = 1000
MAX_PG_INT = 2_147_483_647
DISK_FLOOR = 4 * 2**30  # room for one action's scratch, checkpoints and theory modules
POST_RESULT_SECONDS = 120
PROCESS_STOP_GRACE_SECONDS = 2
PHASE_FIELDS = (
    "memory_wait",
    "claim",
    "idle",
    "lease",
    "release",
    "before_hol",
    "hol",
    "after_hol",
    "exec",
    "complete",
    "after_result",
)

FAILURES = frozenset(
    {
        "proof",
        "tactic-timeout",
        "memory",
        "input-missing",
        "publish",
        "toolchain",
        "disk",
        "spec-rejected",
        "internal",
        "script",
        "timeout",
        "unavailable",
        "ahead-abandoned",  # an action claimed ahead of its parents gave up; it is built once they are done
        "memory_refused",
        "declined",  # a worker being scaled in gave the claim back before starting it
    }
)

FINAL_FAILURES = frozenset({"proof", "tactic-timeout", "script", "timeout"})


class FormatError(ValueError):
    """A batch or result record that doesn't follow holbuild's format."""


@dataclass(frozen=True)
class DepsHeapReport:
    """exec-action's ``<result>.deps-heap``: its ``seq``-th HOL child launch started from ``value``."""

    seq: int
    value: DepsHeap


@dataclass(frozen=True)
class BatchAction:
    input_key: str
    ac_key: str
    spec_sha256: str
    theory: str


@dataclass(frozen=True)
class InlineBlob:
    """A small file a client sent inline with a one-action batch, as lowercase hex of the bytes hashing to sha256."""

    sha256: str
    hex: str

    @classmethod
    def from_hex(cls, sha256: str, content: str) -> "InlineBlob":
        _expect(SHA256, sha256, "inline sha256")
        _expect(_INLINE_HEX, content, "inline content")
        if hashlib.sha256(bytes.fromhex(content)).hexdigest() != sha256:
            raise FormatError(f"inline content does not hash to {sha256}")
        return cls(sha256, content)


@dataclass(frozen=True)
class AheadParent:
    """A parent still building when its child was claimed ahead of it."""

    input_key: str
    spec_sha256: str


@dataclass(frozen=True)
class RunOutput:
    key: str
    output: str

    def __post_init__(self) -> None:
        _expect(SHA256, self.key, "producer key")
        _expect(_OUTPUT_NAME, self.output, "producer output")


@dataclass
class Batch:
    actions: list[BatchAction] = field(default_factory=list)
    edges: list[tuple[str, str]] = field(default_factory=list)  # (input_key, parent input_key)
    inline: list[InlineBlob] = field(default_factory=list)
    run_inputs: list[RunOutput] = field(default_factory=list)


@dataclass(frozen=True)
class Missing:
    kind: str  # "theory" or "blob"
    key: str


@dataclass(frozen=True)
class ProofSource:
    file: str
    deps: str


@dataclass(frozen=True)
class TheoryOutputs:
    dat_digest: str
    sig_sha256: str
    sml_sha256: str
    ui_sha256: str
    uo_sha256: str
    extras: dict[str, str]

    def __post_init__(self) -> None:
        _expect(re.compile(r"[0-9a-f]{40}"), self.dat_digest, "dat_digest")
        for sha in (self.sig_sha256, self.sml_sha256, self.ui_sha256, self.uo_sha256, *self.extras.values()):
            _expect(SHA256, sha, "theory output")

    @classmethod
    def parse(cls, text: str) -> "TheoryOutputs":
        try:
            value = cast(dict[str, str | dict[str, str]], json.loads(text))
            match value:
                case {
                    "dat_digest": str(dat),
                    "sig_sha256": str(sig),
                    "sml_sha256": str(sml),
                    "ui_sha256": str(ui),
                    "uo_sha256": str(uo),
                    "extras": dict() as extras,
                }:
                    return cls(dat, sig, sml, ui, uo, extras)
                case _:
                    raise FormatError("invalid theory output identities")
        except (AttributeError, TypeError, ValueError) as error:
            raise FormatError("invalid theory output identities") from error


@dataclass(frozen=True)
class ScanLog:
    primary_end: int
    trailer_start: int

    def __post_init__(self) -> None:
        if not 0 <= self.primary_end <= self.trailer_start <= MAX_PG_INT:
            raise FormatError("invalid scan log boundaries")

    @classmethod
    def parse(cls, text: str | None, log: str | None, failure: str | None) -> "ScanLog | None":
        if text is None:
            return None
        fields = text.split(" ")
        if failure is None or not log or len(fields) != 2 or not all(x.isascii() and x.isdecimal() for x in fields):
            raise FormatError("invalid scan-log record")
        primary, trailer = map(int, fields)
        log_fields = log.split(" ")
        if (
            len(log_fields) != 2
            or not log_fields[1].isascii()
            or not log_fields[1].isdecimal()
            or trailer >= int(log_fields[1])
        ):
            raise FormatError("scan trailer lies outside the log")
        return cls(primary, trailer)


@dataclass(frozen=True)
class Result:
    spec_sha256: str
    input_key: str | None  # holbuild leaves it empty when the spec couldn't be read
    status: str  # built | cached | failed
    failure: str | None
    missing: Missing | None  # the first input missing
    peak_rss_mb: int | None
    log_sha256: str | None
    # Durations in ms; started/finished and hol/publish/log start/end are Unix ms.
    # rebuilt is 1 for a source build, 0 for a cache hit or failure. Memory in MiB, under hyphenated names no phase
    # has: peak-rss-mb (exec-action's HOL peak), anon-cap-mb and peak-anon-mb (the worker's process-tree RssAnon cap
    # and its peak sample).
    timings: dict[str, int] | None = None
    detail: str | None = None  # why a failure with no log failed, as sanitize_detail leaves it
    # The spec's deps-key, which the worker adds: the dependency context whose shared heap the action loaded.
    deps_key: str | None = None
    missing_more: tuple[Missing, ...] = ()  # the other inputs missing, which holbuild before 0.14.89 doesn't report
    # What a memory failure's evidence shows: poly-out-of-store, kernel-oom, both, or sigkill-unknown (the worker's,
    # for an exec-action killed without a record). Later holbuilds may name others.
    memory_cause: str | None = None
    max_heap_mb: int | None = None  # the --max-heap the worker ran exec-action under, which the worker adds
    # False when the spec says no-checkpoint-saves=true or skip-checkpoints=true, which the worker adds: the action
    # saved no checkpoints.
    checkpoint_saves: bool = True
    # True when the spec says checkpoint-target=true, which the worker adds: the build saved checkpoints as it ran,
    # where any other saves only a failed proof's prefix.
    checkpoint_target: bool = False
    # True when the record says publication=pending: the build answered before uploading the saved state it left,
    # and its worker posts /published when the upload ends.
    publication_pending: bool = False
    # A pending upload of a new dependency heap, shared by more than this theory.
    publication_deps: bool = False
    start_memory: StartMemory | None = None
    # The log of a final proof, tactic-timeout, script or timeout failure of at most INLINE_MAX_BYTES, hashing to
    # log_sha256, which exec-action --inline-log adds.
    log_inline: bytes | None = None
    scan_log: ScanLog | None = None
    proof_attempt: str | None = None
    proof_source: ProofSource | None = None
    toolchain_exact: str | None = None
    # What the action's last HOL run started from, and the shared dependency heap's key, which holbuild adds.
    deps_heap: str | None = None
    heap_key: str | None = None
    outputs: TheoryOutputs | None = None

    def __post_init__(self) -> None:
        if self.outputs is not None and self.status == "failed":
            raise FormatError("failed actions carry no theory outputs")

    @property
    def execution_log_sha256(self) -> str | None:
        return None if self.status == "cached" else self.log_sha256


def sanitize_detail(text: str) -> str:
    """``text`` as a result record's ``detail``: one line of printable ASCII, every other character a space,
    cut to ``DETAIL_MAX`` characters, as ``holbuild exec-action`` writes it."""
    return "".join(c if " " <= c <= "~" else " " for c in text[:DETAIL_MAX])


def _expect(pattern: re.Pattern[str], value: str, what: str) -> str:
    if not pattern.fullmatch(value):
        raise FormatError(f"bad {what}: {value!r}")
    return value


def parse_deps_heap_report(text: str) -> DepsHeapReport:
    match text.split():
        case [seq, value] if seq.isdigit() and DEPS_HEAP.fullmatch(value):
            return DepsHeapReport(int(seq), cast(DepsHeap, value))
        case _:
            raise FormatError(f"bad deps-heap report: {text!r}")


def _record_lines(text: str, header: str) -> list[str]:
    lines = text.splitlines()
    if not lines or lines[0] != header:
        raise FormatError(f"expected header {header!r}, got {lines[0] if lines else ''!r}")
    return lines[1:]


def parse_batch(text: str) -> Batch:
    """Parse a batch with unique actions and edges forming an acyclic graph."""
    batch = Batch()
    keys: set[str] = set()
    for line in _record_lines(text, "holbuild-action-batch-v1"):
        if not line:
            continue
        match line.split(" "):
            case ["action", input_key, ac_key, spec, theory]:
                if input_key in keys:
                    raise FormatError(f"duplicate action {input_key}")
                keys.add(input_key)
                batch.actions.append(
                    BatchAction(
                        _expect(SHA256, input_key, "input key"),
                        _expect(SHA256, ac_key, "ac key"),
                        _expect(SHA256, spec, "spec sha256"),
                        _expect(THEORY, theory, "theory"),
                    )
                )
            case ["edge", input_key, parent]:
                batch.edges.append((input_key, parent))
            case ["run-input", key, name]:
                batch.run_inputs.append(RunOutput(key, name))
            case ["inline", sha256, content]:
                batch.inline.append(_inline_blob(sha256, content, batch.inline))
            case _:
                raise FormatError(f"bad batch line: {line!r}")
    if batch.inline and len(batch.actions) != 1:
        raise FormatError("inline files ride only with a batch of one action")
    if any(output.key in keys for output in batch.run_inputs):
        raise FormatError("a run batch cannot consume its own outputs")
    _check_edges(batch.edges, keys)
    return batch


def _check_edges(edges: list[tuple[str, str]], keys: set[str]) -> None:
    graph: dict[str, set[str]] = {}
    for input_key, parent in edges:
        if input_key not in keys or parent not in keys or input_key == parent:
            raise FormatError(f"edge {input_key} {parent} does not join two actions of the batch")
        parents = graph.setdefault(input_key, set())
        if parent in parents:
            raise FormatError("duplicate edge")
        parents.add(parent)
    try:
        graphlib.TopologicalSorter(graph).prepare()
    except graphlib.CycleError as cycle:
        raise FormatError(f"the edges form a cycle: {' -> '.join(cast(list[str], cycle.args[1]))}") from None


def _inline_blob(sha256: str, content: str, earlier: list[InlineBlob]) -> InlineBlob:
    inline = InlineBlob.from_hex(sha256, content)
    if any(blob.sha256 == sha256 for blob in earlier):
        raise FormatError(f"duplicate inline {sha256}")
    if len(earlier) == INLINE_MAX_BLOBS:
        raise FormatError(f"more than {INLINE_MAX_BLOBS} inline files")
    return inline


def _merge_phase(name: str, old: int | None, ms: int) -> int:
    """Fold a repeated phase as exec-action's merge_phases does: releases
    before 0.14.72 repeat names.  *start and *end are epoch timestamps."""
    if old is None:
        return ms
    if name.endswith("start"):
        return min(old, ms)
    if name.endswith("end"):
        return max(old, ms)
    return old + ms


def _missing(item: str) -> Missing:
    match item.split(" "):
        case ["theory", key]:
            return Missing("theory", _expect(SHA256, key, "missing theory"))
        case ["blob", key]:
            return Missing("blob", _expect(SHA256, key, "missing blob"))
        case _:
            raise FormatError(f"bad missing: {item!r}")


def _log_inline(text: str, failure: str | None, log_sha256: str | None) -> bytes:
    """A failure's log carried in its result: only a final failure's, which the coordinator doesn't retry, so the log
    it keeps always belongs to the action's last log_sha256."""
    if failure not in FINAL_FAILURES:
        raise FormatError(f"log-inline with failure {failure!r}")
    content = bytes.fromhex(_expect(_INLINE_HEX, text, "log-inline"))
    if hashlib.sha256(content).hexdigest() != log_sha256:
        raise FormatError(f"log-inline does not hash to log {log_sha256}")
    return content


def _result_fields(text: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    for line in _record_lines(text, "holbuild-action-result-v1"):
        if not line:
            continue
        name, sep, value = line.partition("=")
        if not sep:
            raise FormatError(f"bad result line: {line!r}")
        fields[name] = value
    return fields


def _unsigned(fields: dict[str, str], name: str, *, ascii_only: bool = True) -> int | None:
    text = fields.get(name)
    if text is None:
        return None
    if not text.isdecimal() or (ascii_only and not text.isascii()):
        raise FormatError(f"bad {name}: {text!r}")
    return int(text)


def _bool_field(fields: dict[str, str], name: str, *, default: bool) -> bool:
    match fields.get(name):
        case None:
            return default
        case "true":
            return True
        case "false":
            return False
        case value:
            raise FormatError(f"bad {name}: {value!r}")


def _timings(fields: dict[str, str], peak: int | None) -> dict[str, int] | None:
    timings: dict[str, int] = {}
    if "phase-ms" in fields:
        for item in fields["phase-ms"].split(","):
            name, sep, ms = item.partition(":")
            if not (sep and PHASE.fullmatch(name) and ms.isascii() and ms.isdigit()):
                raise FormatError(f"bad phase-ms: {fields['phase-ms']!r}")
            timings[name] = _merge_phase(name, timings.get(name), int(ms))
    for name in ("anon-cap-mb", "peak-anon-mb"):
        if (mb := _unsigned(fields, name)) is not None:
            timings[name] = mb
    if peak is not None:
        timings["peak-rss-mb"] = peak
    if (wall := _unsigned(fields, "wall-ms")) is not None:
        if "wall" in timings:
            raise FormatError(f"bad wall-ms: {wall!r}")
        timings["wall"] = wall
    return timings or None


def _start_memory(value: str) -> StartMemory:
    available, sep, age = value.partition(",")
    try:
        age_seconds = float(age)
    except ValueError as error:
        raise FormatError("bad start-memory age") from error
    if not (sep and len(available) <= 19 and available.isascii() and available.isdigit() and 0 <= age_seconds <= 1e9):
        raise FormatError("bad start-memory reading")
    available_bytes = int(available)
    if available_bytes >= 1 << 63:
        raise FormatError("bad start-memory reading")
    return StartMemory(available_bytes, age_seconds)


def _optional_pattern(fields: dict[str, str], name: str, pattern: re.Pattern[str]) -> str | None:
    value = fields.get(name)
    return _expect(pattern, value, name) if value else None


def _proof_receipt(
    fields: dict[str, str], log_sha256: str | None, *, cached: bool
) -> tuple[str | None, ProofSource | None, str | None]:
    attempt = _optional_pattern(fields, "proof-attempt", re.compile(r"[0-9A-F]{16}"))
    if attempt is not None and log_sha256 is None and not cached:
        raise FormatError("proof-attempt requires a log")
    toolchain_exact = (
        _expect(SHA256, fields["toolchain-exact"], "toolchain-exact") if "toolchain-exact" in fields else None
    )
    if "proof-source" not in fields:
        if toolchain_exact is not None:
            raise FormatError("toolchain-exact requires a proof-source")
        return attempt, None, None
    if attempt is None:
        raise FormatError("proof-source requires a proof-attempt")
    file, _, deps = fields["proof-source"].partition(" ")
    source = ProofSource(_expect(SHA256, file, "proof source"), _expect(SHA256, deps, "proof dependencies"))
    return attempt, source, toolchain_exact


def parse_result(text: str) -> Result:
    """Parse the record written by holbuild exec-action --result."""
    fields = _result_fields(text)
    status = fields.get("status")
    if status not in ("built", "cached", "failed"):
        raise FormatError(f"bad status: {status!r}")
    failure = fields.get("failure")
    if (failure is None) != (status != "failed") or (failure is not None and failure not in FAILURES):
        raise FormatError(f"status {status} with failure {failure!r}")
    publication = fields.get("publication")
    if publication not in (None, "pending"):
        raise FormatError(f"bad publication: {publication!r}")
    publication_scope = fields.get("publication-scope")
    if publication_scope is not None and (publication != "pending" or publication_scope != "deps"):
        raise FormatError(f"bad publication-scope: {publication_scope!r}")
    peak = _unsigned(fields, "peak-rss-mb", ascii_only=False)
    log = fields.get("log")
    log_sha256 = _expect(SHA256, log.split(" ")[0], "log") if log else None
    proof_attempt, proof_source, toolchain_exact = _proof_receipt(fields, log_sha256, cached=status == "cached")
    outputs = TheoryOutputs.parse(fields["outputs"]) if "outputs" in fields else None
    return Result(
        spec_sha256=_expect(SHA256, fields.get("spec", ""), "spec"),
        input_key=_optional_pattern(fields, "input-key", SHA256),
        status=status,
        failure=failure,
        missing=_missing(fields["missing"]) if "missing" in fields else None,
        missing_more=tuple(map(_missing, fields["missing-more"].split(","))) if fields.get("missing-more") else (),
        peak_rss_mb=peak,
        log_sha256=log_sha256,
        timings=_timings(fields, peak),
        detail=sanitize_detail(fields["detail"]) if fields.get("detail") else None,
        deps_key=_optional_pattern(fields, "deps-key", SHA256),
        memory_cause=_optional_pattern(fields, "memory-cause", MEMORY_CAUSE),
        max_heap_mb=_unsigned(fields, "max-heap-mb"),
        checkpoint_saves=_bool_field(fields, "checkpoint-saves", default=True),
        checkpoint_target=_bool_field(fields, "checkpoint-target", default=False),
        publication_pending=publication == "pending",
        publication_deps=publication_scope == "deps",
        start_memory=_start_memory(fields["start-memory"]) if "start-memory" in fields else None,
        log_inline=_log_inline(fields["log-inline"], failure, log_sha256) if "log-inline" in fields else None,
        scan_log=ScanLog.parse(fields.get("scan-log"), log, failure),
        proof_attempt=proof_attempt,
        proof_source=proof_source,
        toolchain_exact=toolchain_exact,
        deps_heap=_optional_pattern(fields, "deps-heap", DEPS_HEAP),
        heap_key=_optional_pattern(fields, "heap-key", SHA256),
        outputs=outputs,
    )
