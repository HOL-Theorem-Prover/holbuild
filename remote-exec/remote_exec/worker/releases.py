import fcntl
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from hashlib import sha256
from pathlib import Path

from remote_exec.cache import blob_key, cache_nodes, preferred_identities, ranked_nodes
from remote_exec.formats import SHA256, InlineBlob

from .lifecycle import Drain, DrainStopped, stop_group


RELEASE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")
COMPLETE = ".complete"
MIN_SANDBOX_RELEASE = (0, 13, 58)
MIN_TOOLCHAIN_SANDBOX_RELEASE = (0, 14, 0)
SOLVER_ENV = (
    "HOL4_Z3_EXECUTABLE", "HOL4_CVC_EXECUTABLE", "HOL4_CSDP_EXECUTABLE", "HOL4_EPROVER_EXECUTABLE",
    "HOL4_VAMPIRE_EXECUTABLE", "HOL4_ZIPPERPOSITION_EXECUTABLE", "HOL4_JAVA_EXECUTABLE", "HOL4_KODKODI",
    "MINISAT_HOME",
)
EXEC_ACTION_ENV = (
    "PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "CURL_CA_BUNDLE", "SSL_CERT_FILE", "SSL_CERT_DIR", *SOLVER_ENV
)
PROXY_ENV = ("http_proxy", "https_proxy", "all_proxy", "no_proxy")  # in either case
_PREPARE_POLL_SECONDS = 0.1
_CHECKED_SANDBOX: set[tuple[str, str]] = set()
ONE_NODE_RETRY_DELAYS = (1.0, 2.0, 4.0, 8.0, 15.0, 15.0, 15.0, 15.0, 15.0)


def _local_spec(cache: str, digest: str) -> bytes | None:
    try:
        spec = (Path(cache) / "blobs" / digest).read_bytes()
    except OSError:
        return None
    return spec if sha256(spec).hexdigest() == digest else None


class Unreleased(Exception):
    """The action was exported by a holbuild version that has no release to build."""


class CacheUnavailable(RuntimeError):
    """The remote cache gave no answer, 429, 5xx or a transfer cut short, as while it restarts."""


class MissingSpec(RuntimeError):
    """Every remote cache returned 404 for the action spec."""


def exec_action_env(*, version: str, discovery_config: str | None = None) -> dict[str, str]:
    # Keep the worker's coordinator token out of build environments.
    env = {
        name: value
        for name, value in os.environ.items()
        if (name in EXEC_ACTION_ENV or name.lower() in PROXY_ENV or name.startswith("HOLBUILD_"))
        and name not in ("HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN", "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG")
        and not name.startswith("HOLBUILD_REMOTE_EXEC_")
    }
    if discovery_config is not None:
        env["HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG"] = discovery_config
    if tuple(map(int, version.split("."))) < MIN_TOOLCHAIN_SANDBOX_RELEASE:
        name = "HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES"
        entries = env.get(name, "").split()
        if "*" in entries:
            remaining = [entry for entry in entries if entry != "*"]
            if remaining:
                env[name] = " ".join(remaining)
            else:
                # Older clients lack toolchain confinement; retain their canonical HOL default.
                del env[name]
    return env


@dataclass(frozen=True)
class SpecHead:
    version: str
    deps_key: str | None
    checkpoint_saves: bool
    checkpoint_target: bool
    text: bytes = field(repr=False)


@dataclass(frozen=True)
class Releases:
    """Workers sharing the release root wait for one build per version."""

    root: str
    source_url: str
    remote_cache: str
    curl_config: str | None
    baked_root: str = field(default="/opt/holbuild-baked", kw_only=True)
    discovery_config: str | None = field(default=None, kw_only=True)
    drain: Drain = field(default_factory=Drain, kw_only=True, compare=False)
    min_release: tuple[int, int, int] = field(default=MIN_SANDBOX_RELEASE, kw_only=True)

    check_preparing: Callable[[], None] | None = field(default=None, kw_only=True, compare=False, repr=False)

    def _wait(self, delay: float) -> None:
        check = self.check_preparing
        if check is None:
            if self.drain.stop.wait(delay):
                raise DrainStopped
            return
        until = time.monotonic() + delay
        while True:
            check()
            left = until - time.monotonic()
            if left <= 0:
                return
            if self.drain.stop.wait(min(left, _PREPARE_POLL_SECONDS)):
                raise DrainStopped

    def _run(
        self,
        command: list[str],
        *,
        timeout: float | None = None,
        env: dict[str, str] | None = None,
        stdin: int | None = None,
        stdout: int | None = None,
    ) -> subprocess.CompletedProcess[bytes]:
        check = self.check_preparing
        if check is None:
            with self.drain.interruptible():
                return subprocess.run(
                    command, timeout=timeout, env=env, stdin=stdin,
                    stdout=subprocess.PIPE if stdout is None else stdout,
                    stderr=subprocess.PIPE if stdout is None else None, check=False,
                )
        check()
        process = subprocess.Popen(
            command, stdin=stdin,
            stdout=subprocess.PIPE if stdout is None else stdout,
            stderr=subprocess.PIPE if stdout is None else None, env=env, start_new_session=True,
        )
        try:
            with self.drain.interruptible():
                out, err = self._communicate(process, check, timeout)
            return subprocess.CompletedProcess(command, process.wait(), out or b"", err or b"")
        finally:
            if process.poll() is None:
                stop_group(process)

    @staticmethod
    def _communicate(
        process: subprocess.Popen[bytes], check: Callable[[], None],
        timeout: float | None = None,
    ) -> tuple[bytes | None, bytes | None]:
        deadline = None if timeout is None else time.monotonic() + timeout
        while True:
            check()
            wait = _PREPARE_POLL_SECONDS if deadline is None else min(_PREPARE_POLL_SECONDS, deadline - time.monotonic())
            if timeout is not None and wait <= 0:
                raise subprocess.TimeoutExpired(process.args, timeout)
            try:
                return process.communicate(timeout=wait)
            except subprocess.TimeoutExpired:
                continue

    def _check_sandbox(self, executable: str, version: str) -> None:
        key = (executable, version)
        if key not in _CHECKED_SANDBOX:
            self._run(
                [executable, "sandbox-check"], stdin=subprocess.DEVNULL, stdout=1,
                timeout=30, env=exec_action_env(version=version),
            ).check_returncode()
            _CHECKED_SANDBOX.add(key)

    def _lock(self, fd: int) -> None:
        if self.check_preparing is None:
            with self.drain.interruptible():
                fcntl.flock(fd, fcntl.LOCK_EX)
            return
        while True:
            self.check_preparing()
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                self._wait(_PREPARE_POLL_SECONDS)

    def read_spec(
        self, spec_sha256: str, inline: Sequence[InlineBlob] = (), *, local_cache: str | None = None, local_only: bool = False
    ) -> SpecHead:
        """Take the spec from verified inline files, the same-host cache, or the remote cache."""
        spec = next((bytes.fromhex(blob.hex) for blob in inline if blob.sha256 == spec_sha256), None)
        if spec is None and local_cache is not None:
            spec = _local_spec(local_cache, spec_sha256)
        if spec is None and local_only:
            raise MissingSpec(f"spec {spec_sha256} is no longer in the host cache")
        # Older clients write to /cas/; since 0.15.0 they write compressed specs to /ac/.
        if spec is None:
            spec = self._fetch_spec(spec_sha256, f"cas/{spec_sha256}", spec_sha256)
        if spec is None:
            compressed = self._fetch_spec(spec_sha256, f"ac/{blob_key(spec_sha256)}", blob_key(spec_sha256))
            if compressed is None:
                raise MissingSpec(f"spec {spec_sha256} is missing from the remote cache: HTTP 404")
            # zstd checks the frame's checksum; exec-action checks the spec's digest.
            with tempfile.TemporaryFile() as source:
                source.write(compressed)
                source.seek(0)
                decoded = self._run(["zstd", "-dcq"], stdin=source.fileno())
            if decoded.returncode != 0:
                raise RuntimeError(f"spec {spec_sha256} in the remote cache is corrupt: {decoded.stderr.decode().strip()}")
            spec = decoded.stdout
        lines = spec.decode(errors="replace").splitlines()
        versions = [line.removeprefix("holbuild-version=") for line in lines if line.startswith("holbuild-version=")]
        if len(versions) != 1:
            raise RuntimeError(f"spec {spec_sha256} has {len(versions)} holbuild-version lines, expected 1")
        # exec-action checks the spec itself; a deps-key that isn't one line of a SHA-256 is only left unreported.
        deps_keys = [line.removeprefix("deps-key=") for line in lines if line.startswith("deps-key=")]
        deps_key = deps_keys[0] if len(deps_keys) == 1 and SHA256.fullmatch(deps_keys[0]) else None
        head = lines[: lines.index("action-text")] if "action-text" in lines else lines
        saves = not {"option no-checkpoint-saves=true", "option skip-checkpoints=true"} & set(head)
        return SpecHead(versions[0], deps_key, saves, "option checkpoint-target=true" in head, spec)

    def _fetch_spec(self, spec_sha256: str, path: str, digest: str) -> bytes | None:
        # A ring can fail over. Retry a lone node within the deadline, or until the worker drains.
        nodes = cache_nodes(self.remote_cache)
        delays = iter(ONE_NODE_RETRY_DELAYS if len(nodes) == 1 else ())
        deadline = time.monotonic() + sum(ONE_NODE_RETRY_DELAYS)
        while True:
            try:
                return self._fetch_spec_once(nodes, spec_sha256, path, digest)
            except CacheUnavailable as error:
                delay = next(delays, None)
                if delay is None or time.monotonic() + delay > deadline:
                    raise
                print(f"{error}; retrying in {delay:g} s", file=sys.stderr, flush=True)
                self._wait(delay)

    def _fetch_spec_once(self, nodes: list[str], spec_sha256: str, path: str, digest: str) -> bytes | None:
        # -g: no URL globbing, whose errors print the URL with any credentials in it.
        # The status follows the body on its own line: 000 when there was no answer.
        # A stalled node is given up on within the retry window, so a cache of one node is asked again.
        command = ["curl", "-fsSLg", "-w", "\n%{http_code}", "--connect-timeout", "5", "--speed-limit", "1",
                   "--speed-time", "30"]
        if self.curl_config is not None:
            command += ["-K", self.curl_config]
        unavailable: str | None = None
        preferred = preferred_identities(os.environ.get("HOLBUILD_REMOTE_CACHE_PREFERRED_URLS"))
        # Every node is asked before a miss: until a node has written a new spec through to the shared store, only
        # that node holds it.  A spec the client sent must be there, so a node that failed leaves it unavailable even
        # when another answered 404.
        for node in ranked_nodes(nodes, digest, preferred):
            # Not check=True: its error would print credentials in the command line.
            try:
                fetched = self._run([*command, f"{node}/{path}"], timeout=120)
            except subprocess.TimeoutExpired:
                unavailable = f"fetching spec {spec_sha256} from the remote cache timed out"
                continue
            body, _, status = fetched.stdout.rpartition(b"\n")
            if fetched.returncode == 0:
                return body
            failure = f"fetching spec {spec_sha256} from the remote cache failed: {fetched.stderr.decode(errors='replace').strip()}"
            if fetched.returncode == 22 and status.startswith(b"4") and status != b"429":
                if status == b"404":
                    continue
                raise RuntimeError(failure)
            unavailable = failure
        if unavailable is not None:
            raise CacheUnavailable(unavailable)
        return None

    def holbuild(self, version: str, *, installed_only: bool = False) -> str:
        """Raise Unreleased for versions the worker cannot obtain or run."""
        if not RELEASE.fullmatch(version):
            raise Unreleased(f"holbuild {version!r} is not a release version")
        if tuple(map(int, version.split("."))) < MIN_SANDBOX_RELEASE:
            raise Unreleased(f"holbuild {version} predates mandatory action isolation")
        if tuple(map(int, version.split("."))) < self.min_release:
            floor = ".".join(map(str, self.min_release))
            raise Unreleased(f"holbuild {version} is older than this worker's minimum release {floor}")
        baked = os.path.join(self.baked_root, f"v{version}", "bin", "holbuild")
        if os.path.isfile(baked) and os.access(baked, os.X_OK):
            if not installed_only:
                self._check_sandbox(baked, version)
            return baked
        directory = os.path.join(self.root, f"v{version}")
        executable = os.path.join(directory, "bin", "holbuild")
        if os.path.exists(os.path.join(directory, COMPLETE)):
            if not installed_only:
                self._check_sandbox(executable, version)
            return executable
        if installed_only:
            raise Unreleased(f"holbuild {version} is no longer installed")
        os.makedirs(self.root, exist_ok=True)
        with open(os.path.join(self.root, f"v{version}.lock"), "a") as lock:
            self._lock(lock.fileno())
            if not os.path.exists(os.path.join(directory, COMPLETE)):
                self._build(version, directory)
        self._check_sandbox(executable, version)
        return executable

    def newest(self, minimum: tuple[int, int, int]) -> tuple[str, str] | None:
        """Find the newest usable release without downloading or building it."""
        found: dict[tuple[int, ...], tuple[str, str]] = {}
        for root, done in ((self.baked_root, os.path.join("bin", "holbuild")), (self.root, COMPLETE)):
            try:
                names = os.listdir(root)
            except OSError:
                continue
            for name in names:
                version = name.removeprefix("v")
                executable = os.path.join(root, name, "bin", "holbuild")
                if (
                    name.startswith("v") and RELEASE.fullmatch(version)
                    and tuple(map(int, version.split("."))) >= minimum
                    and os.path.exists(os.path.join(root, name, done)) and os.access(executable, os.X_OK)
                ):
                    found.setdefault(tuple(map(int, version.split("."))), (version, executable))
        return found[max(found)] if found else None

    def _download(self, version: str, url: str, archive: str) -> None:
        if self.check_preparing is not None:
            # Curl gives a proof call a process it can stop during a stalled transfer.
            downloaded = self._run(["curl", "-qfsSLg", "-o", archive, "-w", "%{http_code}", url], timeout=300)
            if downloaded.returncode == 37 or (downloaded.returncode == 22 and downloaded.stdout == b"404"):
                raise Unreleased(f"holbuild {version} has no release at {url}")
            if downloaded.returncode != 0:
                reason = downloaded.stderr.decode(errors="replace").strip()
                raise RuntimeError(f"could not download holbuild {version}: {reason}")
            return
        try:
            with (
                self.drain.interruptible(),
                urllib.request.urlopen(url, timeout=300) as response,
                open(archive, "wb") as file,
            ):
                shutil.copyfileobj(response, file)
        except urllib.error.HTTPError as error:
            if error.code == 404:
                raise Unreleased(f"holbuild {version} has no release at {url}") from error
            raise
        except urllib.error.URLError as error:
            if isinstance(error.reason, FileNotFoundError):
                raise Unreleased(f"holbuild {version} has no release at {url}") from error
            raise

    def _build(self, version: str, directory: str) -> None:
        # holbuild finds its runtime sources where it was compiled, so it's built in the directory it runs from.
        shutil.rmtree(directory, ignore_errors=True)
        url = self.source_url.format(version=version)
        print(f"building holbuild {version} from {url}", file=sys.stderr, flush=True)
        with tempfile.TemporaryDirectory(dir=self.root) as scratch:
            archive = os.path.join(scratch, "source.tar.gz")
            self._download(version, url, archive)
            check = self.check_preparing

            def member_filter(member: tarfile.TarInfo, dest: str) -> tarfile.TarInfo | None:
                if check is not None:
                    check()
                return tarfile.data_filter(member, dest)

            with self.drain.interruptible(), tarfile.open(archive) as tar:
                tar.extractall(scratch, filter="data" if check is None else member_filter)

            (top,) = [entry for entry in os.listdir(scratch) if entry != "source.tar.gz"]
            os.rename(os.path.join(scratch, top), directory)
        if self.drain.stop.is_set():
            raise DrainStopped
        check = self.check_preparing
        if check is not None:
            check()
        process = subprocess.Popen(["make", "bin/holbuild"], cwd=directory, stdout=2, start_new_session=True)
        try:
            with self.drain.interruptible():
                if check is None:
                    process.wait()
                else:
                    self._communicate(process, check)
                if process.returncode:
                    raise subprocess.CalledProcessError(process.returncode, process.args)
        finally:
            stop_group(process)
        with open(os.path.join(directory, COMPLETE), "w"):
            pass
