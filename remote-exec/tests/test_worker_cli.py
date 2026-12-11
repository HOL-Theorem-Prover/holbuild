import os
import socket
from pathlib import Path

import pytest

from remote_exec.worker import telemetry
from remote_exec.worker.cli import parse_args
from remote_exec.worker.releases import MIN_SANDBOX_RELEASE

COORDINATOR_ARGS = ["--coordinator", "http://coordinator.test", "--cache-limit-gb", "1"]
ARGS = [*COORDINATOR_ARGS, "--remote-cache", "http://cache.test"]


def test_baked_releases_option_overrides_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("REMOTE_EXEC_BAKED_RELEASES", raising=False)
    assert parse_args(ARGS).baked_releases == "/opt/holbuild-baked"
    monkeypatch.setenv("REMOTE_EXEC_BAKED_RELEASES", "/image/releases")
    assert parse_args(ARGS).baked_releases == "/image/releases"
    assert parse_args([*ARGS, "--baked-releases", "/override"]).baked_releases == "/override"


def test_the_upload_setting_comes_from_the_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("REMOTE_EXEC_UPLOAD_BEFORE_RESULT", "true")
    assert parse_args(ARGS).upload_before_result
    assert not parse_args([*ARGS, "--no-upload-before-result"]).upload_before_result


def test_cone_records_are_off_unless_the_environment_turns_them_on(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("REMOTE_EXEC_CONE_RECORDS", raising=False)
    assert not parse_args(ARGS).cone_records
    monkeypatch.setenv("REMOTE_EXEC_CONE_RECORDS", "1")
    assert parse_args(ARGS).cone_records
    assert not parse_args([*ARGS, "--no-cone-records"]).cone_records


def test_protection_minutes_come_from_the_option_else_the_environment_else_180(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("REMOTE_EXEC_PROTECTION_MINUTES", raising=False)
    assert parse_args(ARGS).protection_minutes == 180
    monkeypatch.setenv("REMOTE_EXEC_PROTECTION_MINUTES", "")
    assert parse_args(ARGS).protection_minutes == 180
    monkeypatch.setenv("REMOTE_EXEC_PROTECTION_MINUTES", "10")
    assert parse_args(ARGS).protection_minutes == 10
    assert parse_args([*ARGS, "--protection-minutes", "2880"]).protection_minutes == 2880


@pytest.mark.parametrize("minutes", ["0", "-1", "2881", "1.5", "ten"])
def test_protection_minutes_must_be_a_whole_number_ecs_accepts(
    monkeypatch: pytest.MonkeyPatch, minutes: str
) -> None:
    monkeypatch.delenv("REMOTE_EXEC_PROTECTION_MINUTES", raising=False)
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--protection-minutes", minutes])
    monkeypatch.setenv("REMOTE_EXEC_PROTECTION_MINUTES", minutes)
    with pytest.raises(SystemExit):
        parse_args(ARGS)


@pytest.mark.parametrize("text", ["-1", "nan", "inf"])
def test_drain_seconds_must_be_finite_and_nonnegative(text: str) -> None:
    with pytest.raises(SystemExit):
        parse_args([*ARGS, f"--drain-seconds={text}"])


@pytest.mark.parametrize("seconds", ["0", "-5", "1.5"])
def test_ahead_wait_seconds_must_be_a_positive_whole_number(seconds: str) -> None:
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--ahead-wait-seconds", seconds])


def test_a_worker_takes_one_heap_sharing_mode() -> None:
    assert parse_args([*ARGS, "--share-deps-heap"]).share_deps_heap
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--share-heaps", "--share-deps-heap"])


def test_min_release_is_a_release_no_older_than_mandatory_isolation(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("REMOTE_EXEC_MIN_RELEASE", raising=False)
    assert parse_args(ARGS).min_release == MIN_SANDBOX_RELEASE
    assert parse_args([*ARGS, "--min-release", "0.14.92"]).min_release == (0, 14, 92)
    monkeypatch.setenv("REMOTE_EXEC_MIN_RELEASE", "0.14.92")
    assert parse_args(ARGS).min_release == (0, 14, 92)
    for bad in ("0.13.57", "0.14", "x"):
        with pytest.raises(SystemExit):
            parse_args([*ARGS, "--min-release", bad])


def test_also_claim_accepts_repeats_and_commas() -> None:
    args = parse_args([*ARGS, "--tier", "high", "--also-claim", "standard,high", "--also-claim", "standard"])

    assert args.also_claim == ["standard", "high", "standard"]


def test_claim_wait_is_at_most_50_seconds() -> None:
    assert parse_args([*ARGS, "--claim-wait-seconds", "50"]).claim_wait_seconds == 50
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--claim-wait-seconds", "51"])


def test_worker_cache_ring_from_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("HOLBUILD_REMOTE_CACHE_URL", "http://one.test/,http://two.test///,http://one.test")
    args = parse_args(COORDINATOR_ARGS)
    assert args.remote_cache == "http://one.test,http://two.test"


def test_the_default_worker_name_carries_the_image_digest_the_task_runs(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setattr(telemetry, "BOOT_ID", str(tmp_path / "boot_id"))
    plain = f"{socket.gethostname()}:{os.getpid()}"
    monkeypatch.delenv("REMOTE_EXEC_IMAGE", raising=False)
    assert parse_args(ARGS).name == plain
    monkeypatch.setenv("REMOTE_EXEC_IMAGE", "123.dkr.ecr.eu-west-1.amazonaws.com/holbuild-remote-exec@sha256:" + "ab12" * 16)
    assert parse_args(ARGS).name == plain + "@ab12ab12ab12"
    assert parse_args([*ARGS, "--name", "w1"]).name == "w1"
    monkeypatch.setenv("REMOTE_EXEC_IMAGE", "holbuild-remote-exec:latest")
    assert parse_args(ARGS).name == plain


def test_the_default_worker_name_starts_with_its_host_s_boot_id(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    (tmp_path / "boot_id").write_text("1f2e3d4c-5b6a-4978-8695-a4b3c2d1e0f9\n")
    monkeypatch.setattr(telemetry, "BOOT_ID", str(tmp_path / "boot_id"))
    monkeypatch.setenv("REMOTE_EXEC_IMAGE", "holbuild-remote-exec@sha256:" + "ab12" * 16)
    name = parse_args(ARGS).name
    assert name == f"1f2e3d4c/{socket.gethostname()}:{os.getpid()}@ab12ab12ab12"
    assert parse_args([*ARGS, "--name", "w1"]).name == "w1"


@pytest.mark.parametrize(("vcpus", "workers"), [(16, 16), (32, 32), (48, 48), (64, 65)])
def test_check_worker_resolves_its_host_size(monkeypatch: pytest.MonkeyPatch, vcpus: int, workers: int) -> None:
    monkeypatch.setattr(os, "cpu_count", lambda: vcpus)
    args = parse_args([
        *ARGS, "--checks-only", "--host-workers-by-vcpu", "16:16,32:32,48:48,64:65",
        "--cooperate-dir", "/checks", "--cooperate-margin-gib", "3",
    ])
    assert args.host_workers == workers
    assert args.cooperate_margin_gib == 3


@pytest.mark.parametrize("mapping", ["", "16", "16:4:2", "16:0", "-16:16", "16:16,16:17", "32:32", "16:16,"])
def test_worker_rejects_an_invalid_or_unmapped_host_size(
    monkeypatch: pytest.MonkeyPatch, mapping: str,
) -> None:
    monkeypatch.setattr(os, "cpu_count", lambda: 16)
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--host-workers-by-vcpu", mapping])


@pytest.mark.parametrize(("flag", "value"), [
    ("--host-workers", "2147483648"),
    ("--host-workers-by-vcpu", "16:2147483648"),
])
def test_worker_count_must_fit_the_database_integer(
    monkeypatch: pytest.MonkeyPatch, flag: str, value: str,
) -> None:
    monkeypatch.setattr(os, "cpu_count", lambda: 16)
    with pytest.raises(SystemExit):
        parse_args([*ARGS, flag, value])


def test_worker_options_require_one_host_size_and_a_directory_for_the_budget(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(os, "cpu_count", lambda: 16)
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--host-workers", "16", "--host-workers-by-vcpu", "16:16"])
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--cooperate-margin-gib", "3"])
    with pytest.raises(SystemExit):
        parse_args([*ARGS, "--cooperate-dir", "/checks", "--cooperate-margin-gib", "-1"])
