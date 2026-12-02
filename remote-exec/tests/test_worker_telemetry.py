import os
import tempfile
from pathlib import Path
from types import SimpleNamespace

import pytest

from remote_exec.worker import telemetry as telemetry_module
from remote_exec.worker.telemetry import ExecSpans, HostTelemetry, Phases, child_charge, cpu_times, least_free_bytes
from worker_host import GIB, Host


def test_the_host_report_gives_the_disk_with_the_least_free(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("TMPDIR", str(tmp_path / "tmp"))
    monkeypatch.setenv("HOLBUILD_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path / "python"))
    free = {str(tmp_path / "python"): 50, str(tmp_path / "tmp"): 20, str(tmp_path): 30}
    monkeypatch.setattr(os.path, "exists", lambda path: path in free)
    monkeypatch.setattr(os, "statvfs", lambda path: SimpleNamespace(f_bavail=free[path], f_frsize=2))

    assert least_free_bytes() == 40


def test_a_child_charge_is_the_max_heap_up_to_3072_mib() -> None:
    assert [child_charge(m) for m in (None, 2048, 8192)] == [3072 * 2**20, 2048 * 2**20, 3072 * 2**20]


def test_memory_is_short_while_held_leases_leave_too_little_available(host: Host) -> None:
    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) is None

    host.available(18 * GIB)
    assert "below 3072 MiB plus 16384 MiB kept free" in str(host.memory().shortfall(3 * GIB))


@pytest.mark.parametrize(("running_age", "starting_age"), [(60, 0), (31, 29)])
def test_children_still_starting_count_against_available_memory(host: Host, running_age: int, starting_age: int) -> None:
    host.available(21 * GIB)
    host.lease(3 * GIB, age_s=running_age)
    assert host.memory().shortfall(3 * GIB) is None
    host.lease(3 * GIB, age_s=starting_age)
    assert "less 3072 MiB for children starting" in str(host.memory().shortfall(3 * GIB))


def test_memory_is_short_while_held_leases_fill_the_budget(host: Host) -> None:
    (host.dir / "budget").write_text(f"{8 * GIB}\n")
    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) is None

    host.lease(3 * GIB)
    assert host.memory().shortfall(3 * GIB) == "6144 of 8192 MiB reserved"


def test_leases_nobody_holds_do_not_count(host: Host) -> None:
    host.available(GIB)
    host.lease(60 * GIB, held=False)

    assert host.memory().reserved == 0
    assert host.memory().shortfall(3 * GIB) is None


def test_with_no_lease_held_a_child_starts_whatever_is_available(host: Host) -> None:
    host.available(GIB)
    assert host.memory().shortfall(3 * GIB) is None
    (host.dir / "lock").unlink()
    assert host.memory().shortfall(3 * GIB) is None


def test_iowait_is_not_idle_cpu_time() -> None:
    # user nice system idle iowait irq softirq steal guest guest_nice
    assert cpu_times("cpu  10 1 5 100 20 0 2 0 7 0") == (100, 138)
    with pytest.raises(ValueError, match="cpu line"):
        cpu_times("cpu0 1 2 3 4 5 6 7 8")


def test_host_report_has_idle_cpu_since_the_last_report_and_admissions_view(
    host: Host, telemetry: tuple[HostTelemetry, Path]
) -> None:
    reporter, stat = telemetry
    host.lease(3 * GIB)
    host.lease(3 * GIB)
    first = reporter.report()
    assert first is not None
    assert (first.id, first.cpu_idle_pct, first.leases, first.reserved) == ("b0a7", None, 2, 6 * GIB)
    assert (first.mem_total, first.mem_available, first.memory_short) == (64 * GIB, 40 * GIB, False)

    stat.write_text("cpu  300 0 0 100 0 0 0 0 0 0\n")
    assert (report := reporter.report()) is not None and report.cpu_idle_pct == 25.0
    host.available(10 * GIB)
    stat.write_text("cpu  350 0 0 400 50 0 0 0 0 0\n")
    second = reporter.report()
    assert second is not None
    assert (second.cpu_idle_pct, second.memory_short) == (75.0, True)


def test_cpu_is_measured_over_at_least_the_least_sample_time(
    telemetry: tuple[HostTelemetry, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    reporter, stat = telemetry
    monkeypatch.setattr(telemetry_module, "CPU_SAMPLE_SECONDS", 3600)
    reporter.report()
    stat.write_text("cpu  300 0 0 100 0 0 0 0 0 0\n")
    assert reporter.report().cpu_idle_pct is None
    assert reporter.cpu is not None and reporter.cpu[2] == 0  # still measuring from the first sample


def test_cpu_counters_going_backwards_give_no_idle_share(telemetry: tuple[HostTelemetry, Path]) -> None:
    reporter, stat = telemetry
    stat.write_text("cpu  100 0 0 100 50 0 0 0 0 0\n")
    reporter.report()
    stat.write_text("cpu  100 0 0 200 40 0 0 0 0 0\n")  # iowait fell by 10 while idle rose by 100
    assert reporter.report().cpu_idle_pct is None


@pytest.mark.parametrize(("samples", "expected"), [
    ([(2, False), (1, False), (1, True), (3, False), (1, True), (2, False), (0.5, False)], (3, 5, 2.5)),
    ([(2, False), (1, False)], (3, 0, 0)),
])
def test_exec_time_splits_at_the_first_and_last_hol_child(
    samples: list[tuple[float, bool]], expected: tuple[int, int, float],
) -> None:
    spans = ExecSpans()
    for seconds, hol in samples:
        spans.step(seconds, hol=hol)
    assert (spans.before_hol, spans.hol, spans.after_hol) == expected


def test_phases_taken_start_again_and_can_be_put_back() -> None:
    phases = Phases()
    phases.add("hol", 2.0)
    phases.add("claim", 0.25)

    taken = phases.take()
    assert taken == {**dict.fromkeys(Phases.NAMES, 0.0), "hol": 2.0, "claim": 0.25}
    assert phases.take() == dict.fromkeys(Phases.NAMES, 0.0)
    phases.add("hol", 1.0)
    phases.put_back(taken)
    assert phases.take()["hol"] == 3.0
