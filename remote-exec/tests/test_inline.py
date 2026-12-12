"""Small files a batch carries inline to its worker, and a final failure's log its result carries back."""

import hashlib
import json

import httpx
import pytest

from remote_exec.formats import FormatError, parse_batch, parse_result
from helpers import (
    CLIENT,
    batch,
    batch_text,
    claim,
    claim_named,
    complete,
    inline_line,
    result,
    states,
    submit,
    submit_text,
)

pytestmark = pytest.mark.usefixtures("fresh_rankings")

LOG = b"proof failed\n"


def inline_text(name: str, *contents: bytes) -> str:
    return batch_text([name]) + "".join(map(inline_line, contents))


def failed(name: str, failure: str, log: bytes, *, inline: bool = True, **extra: str) -> str:
    log_field = f"{hashlib.sha256(log).hexdigest()} {len(log)}"
    return result(name, "failed", failure, log=log_field, **({"log_inline": log.hex()} if inline else {}), **extra)


def test_a_one_action_batch_carries_up_to_four_inline_files_of_up_to_64_kib() -> None:
    contents = [b"spec", b"script", b"", b"x" * 65536]
    batch = parse_batch(inline_text("a", *contents))
    assert [bytes.fromhex(blob.hex) for blob in batch.inline] == contents


@pytest.mark.parametrize(
    "lines",
    [
        f"inline {'0' * 64} {b'x'.hex()}\n",
        inline_line(b"x") * 2,
        "".join(inline_line(bytes([i])) for i in range(5)),
        inline_line(b"x" * 65537),
        f"inline {hashlib.sha256(bytes([0xAB])).hexdigest()} AB\n",
    ],
    ids=["bad-hash", "duplicate", "more-than-four", "over-64-kib", "uppercase-hex"],
)
def test_bad_inline_files_are_refused(lines: str) -> None:
    with pytest.raises(FormatError):
        parse_batch(batch_text(["a"]) + lines)


def test_inline_files_are_refused_beside_more_than_one_action() -> None:
    with pytest.raises(FormatError):
        parse_batch(batch_text(["a", "b"]) + inline_line(b"x"))


@pytest.mark.parametrize("failure", ["proof", "tactic-timeout", "script", "timeout"])
def test_a_final_failure_carries_its_log(failure: str) -> None:
    assert parse_result(failed("a", failure, LOG)).log_inline == LOG


@pytest.mark.parametrize(
    "record",
    [
        failed("a", "proof", LOG).replace(f"log-inline={LOG.hex()}", f"log-inline={LOG.hex().upper()}"),
        failed("a", "proof", LOG).replace(f"log-inline={LOG.hex()}", f"log-inline={LOG.hex()}0"),
        failed("a", "proof", LOG).replace(f"log-inline={LOG.hex()}", f"log-inline={b'other'.hex()}"),
        result("a", "failed", "proof", detail="no log", log_inline=LOG.hex()),
        failed("a", "memory", LOG),
        result("a", "built", log_inline=LOG.hex()),
    ],
    ids=["uppercase-hex", "odd-hex", "hash-mismatch", "no-log", "not-final", "passed"],
)
def test_a_log_inline_that_is_bad_or_not_a_final_failures_log_is_refused(record: str) -> None:
    with pytest.raises(FormatError):
        parse_result(record)


async def test_every_claim_of_an_inline_batch_carries_its_files_and_a_plain_batch_none(http: httpx.AsyncClient) -> None:
    await submit_text(http, inline_text("i", b"spec", b"script"))
    claimed = await claim(http)
    assert claimed is not None and claimed["theory"] == "pkg:i"
    assert sorted(claimed["inline"], key=lambda blob: blob["sha256"]) == sorted(
        ({"sha256": hashlib.sha256(c).hexdigest(), "hex": c.hex()} for c in (b"spec", b"script")),
        key=lambda blob: blob["sha256"],
    )

    await submit(http, ["p"])
    claimed = await claim(http)
    assert claimed is not None and claimed["theory"] == "pkg:p" and claimed["inline"] == []


async def test_a_run_batch_with_inline_files_is_refused(http: httpx.AsyncClient) -> None:
    response = await http.post(
        "/v1/batches", content=inline_text("i", b"spec"), params={"class": "run"}, headers=CLIENT
    )
    assert response.status_code == 400


async def test_a_final_failures_log_shows_in_status_and_events(http: httpx.AsyncClient) -> None:
    batch_id = await submit(http, ["a"])
    token = await claim_named(http, "a")
    run_id = "0123456789ABCDEF"
    assert (await complete(http, token, failed("a", "proof", LOG, proof_attempt=run_id))).status_code == 200

    action = (await batch(http, batch_id))["actions"][0]
    assert (action["log_inline"], action["proof_attempt"]) == (LOG.hex(), run_id)
    async with http.stream("GET", f"/v1/batches/{batch_id}/events", headers=CLIENT) as response:
        events = [json.loads(line) async for line in response.aiter_lines() if line]
    assert [(e["state"], e["log_inline"], e["proof_attempt"]) for e in events if e["type"] == "action"] == [
        ("failed", LOG.hex(), run_id)
    ]


@pytest.mark.parametrize("inline", [True, False])
async def test_the_log_shown_is_the_last_attempts(http: httpx.AsyncClient, inline: bool) -> None:
    batch_id = await submit(http, ["a"])
    first = await claim_named(http, "a")
    earlier_run = "0123456789ABCDEF"
    assert (await complete(http, first, result("a", "failed", "publish", proof_attempt=earlier_run))).status_code == 200
    assert (await states(http, batch_id), (await batch(http, batch_id))["actions"][0]["log_inline"]) == (
        {"a": "ready"},
        None,
    )

    last = await claim_named(http, "a")
    assert (await complete(http, last, failed("a", "proof", LOG, inline=inline))).status_code == 200
    action = (await batch(http, batch_id))["actions"][0]
    assert "proof_attempt" not in action
    assert (action["log_sha256"], action["log_inline"]) == (
        hashlib.sha256(LOG).hexdigest(),
        LOG.hex() if inline else None,
    )
