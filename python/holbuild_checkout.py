"""Checkout validation and timing for marked holbuild runs."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
import time
from collections.abc import Generator, Mapping, Sequence
from contextlib import contextmanager
from dataclasses import dataclass, replace
from enum import StrEnum
from functools import lru_cache
from io import BufferedReader
from pathlib import Path
from uuid import UUID

__all__ = [
    "CheckoutRecord",
    "DeclarationRun",
    "DeclarationTiming",
    "EditCheckResult",
    "checkout_identity",
    "edit_check_request",
    "validate_edit_check_result",
    "ProofExecutionOutcome",
    "ProofRun",
    "ProofStepExecution",
    "deducted_proof_time_us",
    "deducted_script_time_us",
    "validate_checkout",
]

_FORMAT = "holbuild-resubmit-record-v3"
_CALLER_EXECUTION_ENV = ("HOLBUILD_CALLER_INVOCATION", "HOLBUILD_REMOTE_EXEC_TOKEN=")


class _Decline(ValueError):
    pass


def _digest(items: Sequence[str]) -> str:
    return hashlib.sha256(b"\0".join(map(os.fsencode, items))).hexdigest()


def _items(text: str) -> list[str]:
    return text.split("\x02") if text else []


def _path_text(text: str) -> str:
    if (
        text.startswith("/")
        and "//" not in text
        and "/./" not in text
        and not text.endswith(("/", "/."))
    ):
        return text
    return str(Path(text))


@dataclass(frozen=True)
class CheckoutRecord:
    path: Path
    fingerprint: str
    theory: str
    script: Path
    deps_key: str
    identity: str


class ProofExecutionOutcome(StrEnum):
    FINISHED = "finished"
    DISCARDED = "discarded"
    FAILED = "failed"
    REPORTED_FAILURE = "reported-failure"
    RETRIED = "retried"


@dataclass(frozen=True)
class ProofStepExecution:
    start_byte: int
    end_byte: int
    began_us: int
    ended_us: int
    probe_us: int
    outcome: ProofExecutionOutcome


@dataclass(frozen=True)
class ProofRun:
    run_id: str
    executions: tuple[ProofStepExecution, ...]

    @classmethod
    def from_log(cls, result_log: str, *, run_id: str | None) -> ProofRun | None:
        """Read executions for the marked attempt named by the verdict."""
        if run_id is None:
            return None
        marker = f"\nholbuild proof-executions-v1\t{run_id}\n"
        start = result_log.rfind(marker)
        if start < 0:
            return None
        start += len(marker)
        end = result_log.find(
            "holbuild proof-executions-end\n\nholbuild probe-points:\n", start
        )
        if end < 0:
            raise ValueError("incomplete proof execution block")
        return cls(run_id, _proof_executions(result_log[start:end]))


def _proof_executions(rows: str) -> tuple[ProofStepExecution, ...]:
    executions = []
    for row in rows.splitlines():
        label, first, last, began, ended, probe, outcome = row.split("\t")
        if label != "holbuild proof-execution":
            raise ValueError(f"invalid proof execution record: {label!r}")
        executions.append(
            ProofStepExecution(
                int(first),
                int(last),
                int(began),
                int(ended),
                int(probe),
                ProofExecutionOutcome(outcome),
            )
        )
    return tuple(executions)


def deducted_proof_time_us(
    executions: Sequence[ProofStepExecution], first_changed_byte: int
) -> int:
    """Use only the executions from the run whose verdict the caller used."""
    return sum(
        step.ended_us - step.began_us - step.probe_us
        for step in executions
        if step.end_byte > first_changed_byte
        and step.outcome
        in (ProofExecutionOutcome.FINISHED, ProofExecutionOutcome.REPORTED_FAILURE)
    )


_DECLARATION_MARKER = "\nholbuild declaration-timings-v1\t"
_DECLARATION_END = "holbuild declaration-timings-end\n"
_DECLARATION_CPU_MARKER = "\nholbuild declaration-cpu-v1\t"
_DECLARATION_CPU_END = "holbuild declaration-cpu-end\n"
_SCRIPT_DECLARATION_KINDS = frozenset(
    ("definition", "datatype", "inductive", "quote", "type", "val", "fun", "expression")
)


def _natural(text: str) -> int:
    number = int(text)
    if number < 0 or str(number) != text:
        raise ValueError(f"invalid declaration timing integer {text!r}")
    return number


@dataclass(frozen=True)
class DeclarationTiming:
    kind: str
    name: str
    start_byte: int
    end_byte: int
    elapsed_us: int | None
    finished: bool
    cpu_us: int | None = None
    gc_us: int | None = None

    @property
    def restored(self) -> bool:
        return self.elapsed_us is None

    @classmethod
    def _from_row(cls, row: str) -> DeclarationTiming:
        prefix, kind, name_hex, start, end, elapsed, finished = row.split("\t")
        if prefix != "holbuild declaration-timing" or finished not in ("true", "false"):
            raise ValueError("invalid declaration timing row")
        name = bytes.fromhex(name_hex)
        first, last = _natural(start), _natural(end)
        if not kind or not name or name.hex() != name_hex or first >= last:
            raise ValueError("invalid declaration identity")
        return cls(
            kind,
            name.decode(),
            first,
            last,
            None if elapsed == "-" else _natural(elapsed),
            finished == "true",
        )


@dataclass(frozen=True)
class DeclarationRun:
    run_id: str
    timings: tuple[DeclarationTiming, ...]

    @classmethod
    def from_block(cls, block: str, *, cpu_block: str | None = None) -> DeclarationRun | None:
        """Decode a declaration block from an already selected verdict."""
        if not block.startswith(_DECLARATION_MARKER) or not block.endswith(_DECLARATION_END):
            return None
        payload = block.removeprefix(_DECLARATION_MARKER).removesuffix(_DECLARATION_END)
        run_id, _, rows = payload.partition("\n")
        if not run_id or not payload.endswith("\n"):
            return None
        timings: list[DeclarationTiming] = []
        boundary = 0
        try:
            for row in rows.split("\n")[:-1]:
                timing = DeclarationTiming._from_row(row)
                if timing.start_byte < boundary or (timing.restored and not timing.finished):
                    return None
                timings.append(timing)
                boundary = timing.end_byte
        except ValueError:
            return None
        result = cls(run_id, tuple(timings))
        return result if cpu_block is None else result._with_cpu_block(cpu_block)

    def _with_cpu_block(self, block: str) -> DeclarationRun:
        header = f"{_DECLARATION_CPU_MARKER}{self.run_id}\n"
        if not block.startswith(header) or not block.endswith(_DECLARATION_CPU_END):
            return self
        executed = {row.start_byte: row for row in self.timings if not row.restored}
        try:
            for line in block.removeprefix(header).removesuffix(_DECLARATION_CPU_END).splitlines():
                prefix, start, end, cpu_us, gc_us = line.split("\t")
                if prefix != "holbuild declaration-cpu":
                    return self
                first, last, cpu, gc = map(_natural, (start, end, cpu_us, gc_us))
                row = executed[first]
                if row.end_byte != last or row.cpu_us is not None or gc > cpu:
                    return self
                executed[first] = replace(row, cpu_us=cpu, gc_us=gc)
        except (ValueError, KeyError):
            return self
        return replace(self, timings=tuple(row if row.restored else executed[row.start_byte] for row in self.timings))

    @classmethod
    def from_log(cls, result_log: str, *, run_id: str | None) -> DeclarationRun | None:
        """Read the named declarations from the ordinary verdict's attempt."""
        if not run_id:
            return None
        marker = f"{_DECLARATION_MARKER}{run_id}\n"
        start = result_log.rfind(marker)
        proof = f"\nholbuild proof-executions-v1\t{run_id}\n"
        end = result_log.rfind(proof)
        if start < 0 or end < start:
            return None
        cpu_start = result_log.rfind(f"{_DECLARATION_CPU_MARKER}{run_id}\n", 0, start)
        cpu_block = result_log[cpu_start:start] if cpu_start >= 0 else None
        return cls.from_block(result_log[start:end], cpu_block=cpu_block)


def deducted_script_time_us(
    timings: Sequence[DeclarationTiming] | None, first_changed_byte: int
) -> int | None:
    """Sum the current run's finished eligible declarations below the change."""
    if timings is None or any(not row.finished for row in timings):
        return None
    total = 0
    for row in timings:
        if row.start_byte >= first_changed_byte and row.kind in _SCRIPT_DECLARATION_KINDS:
            if row.elapsed_us is None:
                return None
            total += row.elapsed_us
    return total


@dataclass(frozen=True)
class _Stamp:
    device: int
    inode: int
    size: int
    mtime_ns: int
    ctime_ns: int

    @classmethod
    def parse(cls, text: str) -> _Stamp:
        dev, ino, size, mtime, ctime = text.split("\x03")
        return cls(
            int(dev, 16),
            int(ino, 16),
            int(size),
            int(mtime.replace("~", "-")),
            int(ctime.replace("~", "-")),
        )

    @classmethod
    def read(cls, path: Path | str, *, regular: bool = False) -> _Stamp:
        st = os.stat(path)
        if regular and not stat.S_ISREG(st.st_mode):
            raise _Decline(f"not a regular file: {path}")
        return cls.from_stat(st)

    @classmethod
    def from_stat(cls, st: os.stat_result) -> _Stamp:
        return cls(st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)

    def matches_recorded(self, recorded: _Stamp) -> bool:
        # Poly/ML rounds POSIX timestamps to the nearest microsecond.
        return (
            self.device == recorded.device
            and self.inode == recorded.inode
            and self.size == recorded.size
            and (self.mtime_ns + 500) // 1000 * 1000 == recorded.mtime_ns
            and (self.ctime_ns + 500) // 1000 * 1000 == recorded.ctime_ns
        )

    def racy_at(self, scan_ns: int) -> bool:
        return max(self.mtime_ns, self.ctime_ns) >= scan_ns - 1_000_000_000


@contextmanager
def _open_regular(
    path: Path | str, *, stamp: _Stamp | None = None
) -> Generator[BufferedReader, None, None]:
    with open(
        path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NONBLOCK)
    ) as stream:
        opened = os.fstat(stream.fileno())
        if not stat.S_ISREG(opened.st_mode):
            raise _Decline(f"not a regular file: {path}")
        if stamp is not None and stamp != _Stamp.from_stat(opened):
            raise _Decline(f"file changed while opening: {path}")
        yield stream


def _verify_digest(path: str, stamp: _Stamp, expected: str) -> None:
    with _open_regular(path, stamp=stamp) as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if digest != expected or stamp != _Stamp.read(path, regular=True):
        raise _Decline(f"file digest or stamp changed: {path}")


_cached_verify_digest = lru_cache(maxsize=4096)(_verify_digest)


@dataclass(frozen=True)
class _Invocation:
    cwd: Path
    executable: Path
    poly: Path
    argv: str
    env_skip: tuple[str, ...]
    env_names: tuple[str, ...]
    env: str
    poly_runtime: str
    check_poly: bool = True

    def matches(
        self,
        cwd: Path,
        executable: Path,
        argv: Sequence[str],
        environment: Mapping[str, str],
    ) -> bool:
        if (
            self.cwd != cwd
            or self.executable != executable
            or self.argv != _digest(argv)
        ):
            return False
        env_skip = self.env_skip + _CALLER_EXECUTION_ENV
        entries = (
            f"{name}={value}"
            for name, value in environment.items()
            if name in self.env_names
            or name.startswith(("HOLBUILD_", "LD_"))
            or name == "GLIBC_TUNABLES"
        )
        if self.env != _digest(
            sorted(
                (
                    entry
                    for entry in entries
                    if entry.split("=", 1)[0] in self.env_names
                    or not entry.startswith(env_skip)
                ),
                key=os.fsencode,
            )
        ):
            return False
        if not self.check_poly:
            return True
        command = environment.get("HOLBUILD_POLY", "poly")
        if "/" in command:
            command = str(cwd / command)
        search_path = os.pathsep.join(
            str(cwd / entry) for entry in os.get_exec_path(environment)
        )
        poly = shutil.which(command, path=search_path)
        return poly is not None and Path(poly).resolve(strict=True) == self.poly


@dataclass(frozen=True)
class _File:
    path: str
    stamp: _Stamp
    racy: bool
    digest: str

    def matches(self, scan_ns: int) -> bool:
        stamp = _Stamp.read(self.path, regular=True)
        if not self.racy and stamp.matches_recorded(self.stamp):
            return True
        verify = _verify_digest if stamp.racy_at(scan_ns) else _cached_verify_digest
        verify(self.path, stamp, self.digest)
        return True


def _readable(path: Path | str) -> bool:
    return os.access(path, os.R_OK)


def _kind(path: Path) -> str:
    if path.is_dir():
        return "d"
    return "f" if _readable(path) else "n"


def _entry(path: Path) -> str | None:
    name = path.name
    if name.startswith("."):
        return None
    source = name.endswith((".sml", ".sig")) or name in (
        "holbuild.toml",
        "holproject.toml",
    )
    if path.is_symlink():
        return "l" + name if source else None
    if path.is_dir():
        return None if name == "_build" else ("d" if _readable(path) else "D") + name
    if source and not name.endswith(("Theory.sml", "Theory.sig")):
        return ("f" if _readable(path) else "F") + name
    return None


@dataclass(frozen=True)
class _Watch:
    path: str
    stamp: _Stamp
    racy: bool
    entries: tuple[str, ...]

    def matches(self, kept: set[str]) -> bool:
        stamp = _Stamp.read(self.path)
        directory = Path(self.path)
        if not directory.is_dir():
            # Declaration watches on cone files are covered by their own digest.
            return self.path in kept or (
                not self.racy and stamp.matches_recorded(self.stamp)
            )
        if self.racy or not stamp.matches_recorded(self.stamp):
            actual = sorted(
                (
                    entry
                    for path in directory.iterdir()
                    if (entry := _entry(path)) is not None
                ),
                key=os.fsencode,
            )
            return tuple(actual) == self.entries and stamp == _Stamp.read(self.path)
        for entry in self.entries:
            kind = entry[0]
            if kind not in "DFf":
                continue
            path = _path_text(os.path.join(self.path, entry[1:]))
            if kind in "DF" and _readable(path):
                return False
            if kind == "f" and path not in kept and not _readable(path):
                return False
        return True


@dataclass(frozen=True)
class _Member:
    path: Path
    kind: str


@dataclass(frozen=True)
class _Directory:
    path: Path
    stamp: _Stamp
    racy: bool


def _absent(path: Path) -> bool:
    try:
        _ = path.lstat()
    except FileNotFoundError:
        return True
    return False


@dataclass(frozen=True)
class _Binding:
    path: Path
    resolved: str

    @classmethod
    def parse(cls, text: str) -> _Binding:
        path, resolved = text.split("\x03")
        return cls(Path(path), resolved)

    def matches(self) -> bool:
        try:
            actual = str(self.path.resolve(strict=True))
        except FileNotFoundError:
            actual = ""
        return self.resolved == actual


@dataclass(frozen=True)
class _Record:
    checkout: CheckoutRecord
    invocation: _Invocation
    caller: _Invocation | None
    absent: tuple[Path, ...]
    bindings: tuple[_Binding, ...]
    members: tuple[_Member, ...]
    watches: tuple[_Watch, ...]
    files: tuple[_File, ...]
    inputs: tuple[_File, ...]
    input_dirs: tuple[_Directory, ...]
    action_head: tuple[str, ...]
    action_tail: tuple[str, ...]

    @classmethod
    def load(cls, path: Path) -> _Record:
        with _open_regular(path) as stream:
            data = stream.read()
        return cls._decode(path, data)

    @classmethod
    @lru_cache(maxsize=4)
    def _decode(cls, path: Path, data: bytes) -> _Record:
        header, *lines = os.fsdecode(data).split("\n")
        if header != _FORMAT or lines[-2:] != ["E", ""]:
            raise _Decline("record format")
        single: dict[str, list[str]] = {}
        members: list[_Member] = []
        watches: list[_Watch] = []
        files: list[_File] = []
        inputs: list[_File] = []
        input_dirs: list[_Directory] = []
        for line in lines[:-2]:
            match line[:1], line[1:].split("\x01"):
                case "M", [member, kind]:
                    members.append(_Member(Path(member), kind))
                case "D", [directory, stamp, racy, entries]:
                    watches.append(
                        _Watch(
                            _path_text(directory),
                            _Stamp.parse(stamp),
                            racy == "1",
                            tuple(_items(entries)),
                        )
                    )
                case ("f" | "u") as kind, [file, stamp, racy, digest]:
                    (files if kind == "f" else inputs).append(
                        _File(
                            _path_text(file), _Stamp.parse(stamp), racy == "1", digest
                        )
                    )
                case "d", [directory, stamp, racy]:
                    input_dirs.append(
                        _Directory(Path(directory), _Stamp.parse(stamp), racy == "1")
                    )
                case "W", fields:
                    if "W" in single:
                        raise _Decline("duplicate caller invocation")
                    single["W"] = fields
                case ("F" | "S" | "n" | "a" | "p" | "C" | "N") as tag, fields:
                    single[tag] = fields
                case "I" | "T" | "x" | "z" | "b", _:
                    pass
                case _:
                    raise _Decline("record entry")
        (fingerprint,) = single["F"]
        (cwd, executable, _, poly, argv, env_skip, env_names, env, poly_runtime) = (
            single["C"]
        )
        invocation = _Invocation(
            Path(cwd),
            Path(executable),
            Path(poly),
            argv,
            tuple(_items(env_skip)),
            tuple(_items(env_names)),
            env,
            poly_runtime,
        )
        caller = None
        if "W" in single:
            executable, argv, env_names, env, check_poly = single["W"]
            if check_poly not in {"0", "1"}:
                raise _Decline("caller Poly/ML check")
            caller = replace(
                invocation,
                executable=Path(executable),
                argv=argv,
                env_names=tuple(_items(env_names)),
                env=env,
                check_poly=check_poly == "1",
            )
        (absent, bindings) = single["N"]
        absent_paths = _items(absent)
        script, *_ = single["S"]
        theory, *_ = single["n"]
        _, _, deps_key, *_ = single["p"]
        action_head, action_tail = single["a"]
        return cls(
            CheckoutRecord(
                path,
                fingerprint,
                theory,
                Path(script),
                deps_key,
                hashlib.sha256(data).hexdigest(),
            ),
            invocation,
            caller,
            tuple(map(Path, absent_paths)),
            tuple(map(_Binding.parse, _items(bindings))),
            tuple(members),
            tuple(watches),
            tuple(files),
            tuple(inputs),
            tuple(input_dirs),
            tuple(_items(action_head)),
            tuple(_items(action_tail)),
        )

    def action_key(self, source_hash: str) -> str:
        lines = (*self.action_head, f"source-sha256={source_hash}", *self.action_tail)
        return hashlib.sha256(os.fsencode("\n".join(lines) + "\n")).hexdigest()

    def matches(self, script: Path) -> bool:
        scan_ns = time.time_ns()
        kept = {file.path for file in self.files}
        checked_script = self.checkout.script
        checked_path = str(checked_script)
        return (
            bool(self.invocation.poly_runtime)
            and checked_script.resolve(strict=True) == script
            and script.is_file()
            and _readable(script)
            and all(_absent(path) for path in self.absent)
            and all(binding.matches() for binding in self.bindings)
            and all(_kind(member.path) == member.kind for member in self.members)
            and all(
                watch.matches(kept)
                for watch in self.watches
                if watch.path != checked_path
            )
            and all(
                not directory.racy
                and _Stamp.read(directory.path).matches_recorded(directory.stamp)
                for directory in self.input_dirs
            )
            and all(
                file.matches(scan_ns)
                for file in self.files
                if file.path != checked_path
            )
            and all(file.matches(scan_ns) for file in self.inputs)
        )


def validate_checkout(
    artifact_root: Path,
    *,
    script: Path,
    executable: Path,
    argv: Sequence[str],
    cwd: Path | None = None,
    environment: Mapping[str, str] | None = None,
) -> CheckoutRecord | None:
    """Check the inputs around one script without starting holbuild.

    Pass the actual build executable, arguments (without argv[0]), working
    directory and environment used for the marked build. Paths can be absolute
    or relative to that working directory. None means to build normally.
    In-process validation requires evidence of the native Poly/ML runtime.
    The edited script's dependency declarations still need checking by the
    build or edit-check request that consumes this record.
    """
    try:
        cwd = (cwd if cwd is not None else Path.cwd()).resolve(strict=True)
        executable = (cwd / executable).resolve(strict=True)
        script = (cwd / script).resolve(strict=True)
        environment = environment if environment is not None else os.environ
        directory = cwd / artifact_root / ".holbuild" / "resubmit"
        records: dict[Path, int] = {}
        for path in directory.iterdir():
            if path.name.startswith(".") or path.suffix == ".tmp":
                continue
            try:
                records[path] = path.stat().st_mtime_ns
            except OSError:
                continue
        for path in sorted(records, key=records.__getitem__, reverse=True):
            try:
                record = _Record.load(path)
            except (OSError, KeyError, ValueError):
                continue
            if record.invocation.matches(cwd, executable, argv, environment) or (
                record.caller is not None
                and record.caller.matches(cwd, executable, argv, environment)
            ):
                return record.checkout if record.matches(script) else None
    except (OSError, RuntimeError, ValueError):
        pass
    return None


@dataclass(frozen=True)
class EditCheckResult:
    verdict: str
    file: str
    record: str
    execution_rows: str = ""
    action: str | None = None
    declaration_rows: str | None = None
    declaration_cpu_rows: str | None = None

    def proof_executions(self, checkout: CheckoutRecord) -> tuple[ProofStepExecution, ...]:
        """Return timing evidence only for a verdict the live checkout can use."""
        if not validate_edit_check_result(checkout, self):
            return ()
        return _proof_executions(self.execution_rows)

    def declaration_timings(self, checkout: CheckoutRecord) -> DeclarationRun | None:
        """Return timing evidence for a verdict the live checkout can use."""
        if self.declaration_rows is None or not validate_edit_check_result(checkout, self):
            return None
        return DeclarationRun.from_block(self.declaration_rows, cpu_block=self.declaration_cpu_rows)


def checkout_identity(checkout_root: Path) -> str:
    return hashlib.sha256(
        os.fsencode(f"host={os.uname().nodename}\nroot={checkout_root.resolve(strict=True)}\n")
    ).hexdigest()


def edit_check_request(
    record: CheckoutRecord,
    *,
    checkout_root: Path,
    action: str,
    attempt: UUID,
    invocation: str,
    source: bytes,
    prepare: bool,
    goal_differences: bool = False,
    host: str | None = None,
) -> bytes:
    """Encode an edit check for POST /v1/calls on the caller's connection."""
    fields = [
        "holbuild-edit-check-v1",
        f"invocation={invocation}",
        f"theory={record.theory}",
        f"action={action}",
        f"attempt={attempt}",
        f"checkout={checkout_identity(checkout_root)}",
        f"record={record.identity}",
        f"file={hashlib.sha256(source).hexdigest()}",
        f"source={source.hex()}",
        f"prepare={'true' if prepare else 'false'}",
    ]
    if host is not None:
        fields.append(f"host={host}")
    if goal_differences:
        fields.append("goal_differences=true")
    if any("\n" in field or "\r" in field for field in fields):
        raise ValueError("edit check field contains a line break")
    return ("\n".join(fields) + "\n").encode()


def validate_edit_check_result(record: CheckoutRecord, result: EditCheckResult) -> bool:
    """Require the same record and live checkout and the exact answered script."""
    if result.verdict not in ("passed", "failed") or result.record != record.identity:
        return False
    try:
        record_stamp = _Stamp.read(record.path, regular=True)
        current = _Record.load(record.path)
        if current.checkout != record:
            return False
        script = record.script.resolve(strict=True)
        stamp = _Stamp.read(script, regular=True)
        with _open_regular(script, stamp=stamp) as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        return (
            digest == result.file
            and result.action == current.action_key(digest)
            and current.matches(script)
            and _Stamp.read(script, regular=True) == stamp
            and _Stamp.read(record.path, regular=True) == record_stamp
        )
    except (OSError, KeyError, RuntimeError, ValueError):
        return False
