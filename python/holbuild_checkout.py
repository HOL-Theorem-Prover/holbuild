"""Checkout validation and proof timing for marked holbuild runs."""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import stat
from collections.abc import Generator, Mapping, Sequence
from contextlib import contextmanager
from dataclasses import dataclass
from enum import StrEnum
from io import BufferedReader
from pathlib import Path

__all__ = [
    "CheckoutRecord",
    "ProofExecutionOutcome",
    "ProofRun",
    "ProofStepExecution",
    "deducted_proof_time_us",
    "validate_checkout",
]

_FORMAT = "holbuild-resubmit-record-v3"
_DIGEST = re.compile(r"[0-9a-f]{64}")
_FINGERPRINT = re.compile(r"[0-9a-f]{64}-[0-9a-f]{64}")
_RECORD_INT = re.compile(r"[0-9]{1,9}")
_STAMP_ID = re.compile(r"(?:0|[1-9A-F][0-9A-F]{0,15})")
_STAMP_TIME = re.compile(r"~?[0-9]+")


class _Decline(ValueError):
    pass


def _digest(items: Sequence[str]) -> str:
    return hashlib.sha256(b"\0".join(map(os.fsencode, items))).hexdigest()


def _items(text: str) -> list[str]:
    return text.split("\x02") if text else []


def _valid_action_target(text: str) -> bool:
    match tuple(line.split(" ") for line in _items(text)):
        case (["target", name], ["source", package, path]):
            target_package, separator, logical = name.partition(":")
            return bool(
                separator
                and target_package
                and target_package == package
                and logical
                and ":" not in logical
                and path
            )
        case _:
            return False


@dataclass(frozen=True)
class CheckoutRecord:
    path: Path
    fingerprint: str
    theory: str
    script: Path
    deps_key: str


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
        end = result_log.find("holbuild proof-executions-end\n\nholbuild probe-points:\n", start)
        if end < 0:
            raise ValueError("incomplete proof execution block")
        rows = result_log[start:end]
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
        return cls(run_id, tuple(executions))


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
        if not (_STAMP_ID.fullmatch(dev) and _STAMP_ID.fullmatch(ino)):
            raise _Decline("stamp identity")
        if not (size.isascii() and size.isdecimal()):
            raise _Decline("stamp size")
        byte_count = int(size)
        if byte_count >= 1 << 62:  # Poly/ML's signed 63-bit Int.
            raise _Decline("stamp size")
        if not (_STAMP_TIME.fullmatch(mtime) and _STAMP_TIME.fullmatch(ctime)):
            raise _Decline("stamp time")
        return cls(
            int(dev, 16),
            int(ino, 16),
            byte_count,
            int(mtime.replace("~", "-")),
            int(ctime.replace("~", "-")),
        )

    @classmethod
    def read(cls, path: Path, *, regular: bool = False) -> _Stamp:
        st = path.stat()
        if regular and not stat.S_ISREG(st.st_mode):
            raise _Decline(f"not a regular file: {path}")
        return cls.from_stat(st)

    @classmethod
    def from_stat(cls, st: os.stat_result) -> _Stamp:
        return cls(st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


@contextmanager
def _open_regular(
    path: Path, *, stamp: _Stamp | None = None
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


def _racy(value: str) -> bool:
    if value not in ("0", "1"):
        raise _Decline(value)
    return value == "1"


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

    def runtime_row_valid(self, input_paths: set[str]) -> bool:
        runtime = Path(self.poly_runtime)
        return not self.poly_runtime or (
            runtime.is_absolute()
            and runtime.name.startswith("libpolyml.so.")
            and runtime != self.poly
            and self.poly_runtime in input_paths
        )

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
                    or not entry.startswith(self.env_skip)
                ),
                key=os.fsencode,
            )
        ):
            return False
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
    path: Path
    stamp: _Stamp
    racy: bool
    digest: str

    def matches(self) -> bool:
        stamp = _Stamp.read(self.path, regular=True)
        if not self.racy and stamp == self.stamp:
            return True
        with _open_regular(self.path, stamp=stamp) as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        return digest == self.digest and stamp == _Stamp.read(self.path, regular=True)


def _readable(path: Path) -> bool:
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
    path: Path
    stamp: _Stamp
    racy: bool
    entries: tuple[str, ...]

    @classmethod
    def parse(cls, path: str, stamp: str, racy: str, entries: str) -> _Watch:
        names = tuple(_items(entries))
        if any(len(name) < 2 or name[0] not in "dDfFlo" for name in names):
            raise _Decline("watch entry")
        return cls(Path(path), _Stamp.parse(stamp), _racy(racy), names)

    def matches(self, kept: set[Path]) -> bool:
        stamp = _Stamp.read(self.path)
        if not self.path.is_dir():
            # Declaration watches on cone files are covered by their own digest.
            return self.path in kept or (not self.racy and stamp == self.stamp)
        if self.racy or stamp != self.stamp:
            actual = sorted(
                (
                    entry
                    for path in self.path.iterdir()
                    if (entry := _entry(path)) is not None
                ),
                key=os.fsencode,
            )
            return tuple(actual) == self.entries and stamp == _Stamp.read(self.path)
        for entry in self.entries:
            path = self.path / entry[1:]
            if entry[0] in "DF" and _readable(path):
                return False
            if entry[0] == "f" and path not in kept and not _readable(path):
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
    absent: tuple[Path, ...]
    bindings: tuple[_Binding, ...]
    members: tuple[_Member, ...]
    watches: tuple[_Watch, ...]
    files: tuple[_File, ...]
    inputs: tuple[_File, ...]
    input_dirs: tuple[_Directory, ...]

    @classmethod
    def load(cls, path: Path) -> _Record:
        with _open_regular(path) as stream:
            header, *lines = os.fsdecode(stream.read()).split("\n")
        if header != _FORMAT or lines[-2:] != ["E", ""]:
            raise _Decline("record format")
        single: dict[str, list[str]] = {}
        members: list[_Member] = []
        watches: list[_Watch] = []
        files: list[_File] = []
        inputs: list[_File] = []
        file_paths: set[str] = set()
        input_paths: set[str] = set()
        input_dirs: list[_Directory] = []
        for line in lines[:-2]:
            match line[:1], line[1:].split("\x01"):
                case "M", [member, kind] if kind in ("d", "f", "n"):
                    members.append(_Member(Path(member), kind))
                case "D", [directory, stamp, racy, entries]:
                    watches.append(_Watch.parse(directory, stamp, racy, entries))
                case (kind, [file, stamp, racy, digest]) if kind in (
                    "f",
                    "u",
                ) and _DIGEST.fullmatch(digest):
                    (file_paths if kind == "f" else input_paths).add(file)
                    (files if kind == "f" else inputs).append(
                        _File(Path(file), _Stamp.parse(stamp), _racy(racy), digest)
                    )
                case "d", [directory, stamp, racy]:
                    input_dirs.append(
                        _Directory(Path(directory), _Stamp.parse(stamp), _racy(racy))
                    )
                case tag, fields if tag in "FITSnapxzCN" and tag and tag not in single:
                    single[tag] = fields
                case _:
                    raise _Decline("record entry")
        (fingerprint,) = single["F"]
        (identity,) = single["I"]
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
        (absent, bindings) = single["N"]
        absent_paths = _items(absent)
        (script, _, _, _, _, _, _) = single["S"]
        (theory, _) = single["n"]
        (_, _) = single["a"]
        (_,) = single["x"]
        (runtime, _, deps_key, target, _, _, _, _) = single["p"]
        (hol_stamp, state_stamp, toolchain_racy) = single["T"]
        (selected, universe) = single["z"]
        _ = _Stamp.parse(hol_stamp)
        _ = _Stamp.parse(state_stamp)
        _ = _racy(toolchain_racy)
        if not (_RECORD_INT.fullmatch(selected) and _RECORD_INT.fullmatch(universe)):
            raise _Decline("plan size")
        identity_hash = hashlib.sha256(
            os.fsencode("\n".join(_items(identity)))
        ).hexdigest()
        if (
            not _FINGERPRINT.fullmatch(fingerprint)
            or path.name != f"{fingerprint}-{identity_hash}"
            or not all(
                _DIGEST.fullmatch(value) for value in (argv, env, runtime, deps_key)
            )
            or not _valid_action_target(target)
            or single.keys() != set("FITSnapxzCN")
            or script not in file_paths
            or not {executable, poly} <= input_paths
            or not invocation.runtime_row_valid(input_paths)
            or (poly_runtime and "/etc/ld.so.preload" not in absent_paths)
        ):
            raise _Decline("record identity")
        return cls(
            CheckoutRecord(path, fingerprint, theory, Path(script), deps_key),
            invocation,
            tuple(map(Path, absent_paths)),
            tuple(map(_Binding.parse, _items(bindings))),
            tuple(members),
            tuple(watches),
            tuple(files),
            tuple(inputs),
            tuple(input_dirs),
        )

    def matches(self, script: Path) -> bool:
        kept = {file.path for file in self.files}
        checked_script = self.checkout.script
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
                if watch.path != checked_script
            )
            and all(
                not directory.racy and _Stamp.read(directory.path) == directory.stamp
                for directory in self.input_dirs
            )
            and all(
                file.matches() for file in self.files if file.path != checked_script
            )
            and all(file.matches() for file in self.inputs)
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
            if record.invocation.matches(
                cwd,
                executable,
                argv,
                environment if environment is not None else os.environ,
            ):
                return record.checkout if record.matches(script) else None
    except (OSError, RuntimeError, ValueError):
        pass
    return None
