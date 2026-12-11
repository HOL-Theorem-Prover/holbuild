import time
from types import SimpleNamespace

import pytest

from remote_exec.worker import protection as protection_module
from remote_exec.worker.protection import Protection
from worker_server import Server


@pytest.mark.parametrize("status", [200, 400])
def test_ecs_refusing_to_protect_an_unprotected_task_with_deployment_blocked_is_reported(
    server: Server, capsys: pytest.CaptureFixture[str], status: int,
) -> None:
    server.protection_status = status
    server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
    protection = Protection(None, server.url)
    assert not protection.set(enabled=True)
    assert not protection.on
    assert "DEPLOYMENT_BLOCKED" in capsys.readouterr().err


@pytest.mark.parametrize("reply", [{"error": {"Code": "AccessDeniedException"}}, {"failure": {"Reason": "TASK_NOT_VALID"}}])
def test_ecs_protection_failures_other_than_deployment_blocked_are_only_logged(
    server: Server, capsys: pytest.CaptureFixture[str], reply: dict[str, object],
) -> None:
    server.protection_reply = reply
    assert Protection(None, server.url).set(enabled=True)
    assert str(next(iter(reply.values()))) in capsys.readouterr().err


def test_reacquisition_retries_an_unknown_clear_and_requires_a_fresh_grant(server: Server) -> None:
    protection = Protection(None, server.url)
    assert protection.set(enabled=True)
    server.protection_status = 500  # ECS may have cleared it all the same
    assert protection.set(enabled=False)
    server.protection_status = 200
    server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
    assert not protection.set(enabled=True)
    assert protection.on is None
    requests = list(server.protection)
    assert not protection.reacquire()
    assert server.protection == requests
    server.protection_reply = {}
    assert protection.set(enabled=False)
    server.protection_reply = {"error": {"Code": "AccessDeniedException"}}
    assert not protection.reacquire()
    server.protection_reply = {}
    assert protection.reacquire()
    assert protection.on is True and not protection.blocked


def test_an_enable_that_got_no_answer_leaves_protection_unknown_but_one_the_agent_refused_leaves_it_off(
    server: Server,
) -> None:
    unanswered = Protection("false", None)  # the command fails: it may have protected the task all the same
    assert unanswered.set(enabled=True)
    assert unanswered.on is None
    assert unanswered.since > 0
    server.protection_reply = {"failure": {"Reason": "TASK_NOT_VALID"}}
    refused = Protection(None, server.url)
    assert refused.set(enabled=True)
    assert refused.on is False


def test_ecs_protection_refused_with_an_http_error_is_logged(
    server: Server, capsys: pytest.CaptureFixture[str]
) -> None:
    server.protection_status = 400
    assert Protection(None, server.url).set(enabled=True)
    assert "HTTP Error 400" in capsys.readouterr().err


def test_without_a_protection_backend_protection_is_never_on() -> None:
    protection = Protection(None, None)
    assert protection.set(enabled=True)
    assert protection.on is False


@pytest.mark.parametrize("unanswered", [False, True])
def test_failed_clear_preserves_the_spell_start(server: Server, unanswered: bool) -> None:
    protection = Protection(None, server.url)
    assert protection.set(enabled=True)
    since = protection.since
    server.protection_status = 500
    protection.set(enabled=False)
    assert protection.on is None
    if unanswered:
        protection.ecs_agent_uri = "http://127.0.0.1:1"
        assert protection.set(enabled=True)
        assert protection.on is None
        protection.ecs_agent_uri = server.url
    server.protection_status = 200
    assert protection.set(enabled=True)
    assert protection.on and protection.since == since


def test_an_ecs_enable_sets_a_window_from_its_request_that_refused_renewals_keep(server: Server) -> None:
    protection = Protection(None, server.url)
    before = time.monotonic()
    assert protection.set(enabled=True)
    until = protection.until
    assert before + 180 * 60 <= until <= time.monotonic() + 180 * 60
    server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
    assert protection.set(enabled=True)
    assert protection.on and protection.until == until


@pytest.mark.parametrize("in_flight", [pytest.param(False, id="already-lapsed"), pytest.param(True, id="in-flight")])
def test_a_refused_protection_renewal_after_its_window_lapses(
    server: Server, monkeypatch: pytest.MonkeyPatch, in_flight: bool
) -> None:
    protection = Protection(None, server.url)
    assert protection.set(enabled=True)
    if in_flight:
        clock = iter((protection.until - 1, protection.until - 1, protection.until))
        monkeypatch.setattr(protection_module, "time", SimpleNamespace(monotonic=lambda: next(clock)))
    else:
        protection.until = time.monotonic() - 1
    server.protection_reply = {"failure": {"Reason": "DEPLOYMENT_BLOCKED"}}
    assert not protection.set(enabled=True)
    assert protection.on is False


@pytest.mark.parametrize("minutes", [None, 10])
def test_ecs_task_protection_is_set_for_its_window_and_cleared(server: Server, minutes: int | None) -> None:
    protection = Protection(None, server.url) if minutes is None else Protection(None, server.url, minutes=minutes)
    window = 180 if minutes is None else minutes
    before = time.monotonic()
    protection.set(enabled=True)
    assert before + window * 60 <= protection.until <= time.monotonic() + window * 60
    protection.set(enabled=False)
    assert server.protection == [{"ProtectionEnabled": True, "ExpiresInMinutes": window}, {"ProtectionEnabled": False}]
