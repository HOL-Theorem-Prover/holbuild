import json
import socket
import threading
from collections.abc import Callable, Iterator
from contextlib import suppress
from dataclasses import asdict, dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

import pytest

from remote_exec.worker.client import Claim

SPEC = "5" * 64
RECORD = f"holbuild-action-result-v1\nspec={SPEC}\ninput-key={'6' * 64}\nstatus=built\n"


@dataclass
class Server:
    url: str = ""
    specs: dict[str, str] = field(default_factory=dict)  # under /cas/
    preparations: list[tuple[str, dict]] = field(default_factory=list)
    preparation_response: Callable[[str], int] = field(default=lambda _: 204)
    start_memory: list[str] = field(default_factory=list)
    completed: list[str] = field(default_factory=list)  # without the memory lines, which go in ``memory``
    completion_draining: list[str | None] = field(default_factory=list)
    memory: list[dict[str, int]] = field(default_factory=list)  # each completion's anon-cap-mb and peak-anon-mb
    protection: list[dict[str, object]] = field(default_factory=list)
    claims: list[dict[str, object]] = field(default_factory=list)
    heartbeats: list[dict[str, object]] = field(default_factory=list)
    lease_posts: list[str] = field(default_factory=list)
    outline_response: Callable[[str], int] = field(default=lambda _: 204)
    published: list[tuple[str, bool, int]] = field(default_factory=list)
    reports: list[dict[str, object]] = field(default_factory=list)
    report_status: int = 204  # 404 from a coordinator older than /v1/work/report
    lease_lost: bool = False
    complete_status: int = 200
    complete_applied: bool | None = True
    build_frame_status: int = 200
    build_frame_posts: int = 0
    build_frame_answering: Callable[[], None] | None = None
    disconnect_complete: bool = False
    unavailable: int = 0  # how many more completes answer 502, as a proxy does while the coordinator restarts
    cut_short: bool = False  # whether /cas/ answers close the connection before the body they announce is sent
    next_claim: Claim | str | None = None
    queued_claims: list[Claim] = field(default_factory=list)  # next_claim's successors, in order
    claim_started: threading.Event = field(default_factory=threading.Event)
    hold_claim: threading.Event | None = None
    claim_status: int = 204
    hold_body: threading.Event | None = None
    dropped: threading.Event | None = None
    spilled: bool = False  # whether a claim finding no work says the host is one claims fill after Spot
    protection_reply: dict[str, object] | None = field(default_factory=dict)
    protection_status: int = 200
    protection_answering: Callable[[], None] | None = None  # runs before each protection answer, as a slow agent
    spec_reads: int = 0  # /cas/ requests
    peers: list[int] = field(default_factory=list)  # each request's client port, one per connection it came on
    tunnels: dict[str, str | None] = field(default_factory=dict)
    keep_alive: bool = True  # whether answers leave the connection open


@pytest.fixture
def server() -> Iterator[Server]:
    state = Server()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def parse_request(self) -> bool:
            state.peers.append(self.client_address[1])
            return super().parse_request()

        def body(self) -> str:
            return self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()

        def reply(self, status: int, body: str = "", headers: dict[str, str] | None = None) -> None:
            self.send_response(status)
            for name, value in (headers or {}).items():
                self.send_header(name, value)
            if not state.keep_alive:
                self.send_header("Connection", "close")
                self.close_connection = True
            self.send_header("Content-Length", str(len(body)))
            with suppress(BrokenPipeError, ConnectionResetError):
                self.end_headers()
                if body and state.hold_body is not None:
                    state.hold_body.wait(15)
                self.wfile.write(body.encode())
                if state.dropped is not None:
                    self.connection.shutdown(socket.SHUT_WR)
                    self.close_connection = True
                    state.dropped.set()

        def do_GET(self) -> None:
            if state.cut_short:
                self.send_response(200)
                self.send_header("Content-Length", "1000")
                self.end_headers()
                self.wfile.write(b"holbuild-action-spec-v1\n")
                self.close_connection = True
                return
            state.spec_reads += self.path.startswith("/cas/")
            spec = state.specs.get(self.path.removeprefix("/cas/"))
            self.reply(404) if spec is None else self.reply(200, spec)

        def do_CONNECT(self) -> None:
            state.tunnels[self.path] = self.headers.get("Proxy-Authorization")
            self.reply(502)

        def do_POST(self) -> None:
            self.path = urlsplit(self.path).path
            body = self.body()
            if self.path.startswith("/moved/"):
                self.send_response(303)
                self.send_header("Location", self.path.removeprefix("/moved"))
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if self.path == "/v1/work/claim":
                state.claims.append(json.loads(body))
                state.claim_started.set()
                if state.hold_claim is not None:
                    state.hold_claim.wait(15)
                claimed, state.next_claim = state.next_claim, state.queued_claims.pop(0) if state.queued_claims else None
                if claimed is None:
                    return self.reply(state.claim_status, headers={"Holbuild-Spilled": "1"} if state.spilled else None)
                return self.reply(200, claimed if isinstance(claimed, str) else json.dumps(asdict(claimed)))
            if self.path.startswith("/v1/build-work/") and "/frames/" in self.path:
                state.build_frame_posts += 1
                if state.build_frame_answering is not None:
                    state.build_frame_answering()
                return self.reply(state.build_frame_status, '{"cursor": 1}')
            if self.path.endswith("/preparation"):
                status = state.preparation_response(body)
                if status == 204:
                    state.preparations.append((self.path.split("/")[3], json.loads(body)))
                return self.reply(status)
            if self.path == "/v1/work/report":
                state.reports.append(json.loads(body))
                return self.reply(state.report_status)
            if self.path.endswith(("/heartbeat", "/complete", "/outlined", "/outline-withdrawn", "/published")):
                event = self.path.rsplit("/", 1)[1]
                state.lease_posts.append(event)
                if event in ("outlined", "outline-withdrawn"):
                    return self.reply(state.outline_response(event))
            if self.path.endswith("/published"):
                state.published.append((self.path.split("/")[3], json.loads(body)["ok"], len(state.claims)))
                return self.reply(204)
            if self.path.endswith("/complete"):
                state.completion_draining.append(self.headers.get("Holbuild-Draining"))
                if state.disconnect_complete:
                    state.disconnect_complete = False
                    self.close_connection = True
                    return
                if state.unavailable > 0:
                    state.unavailable -= 1
                    return self.reply(502)
                if state.complete_status != 200:
                    return self.reply(state.complete_status)
                lines = body.splitlines(keepends=True)
                state.start_memory.extend(line.removeprefix("start-memory=").strip() for line in lines
                                          if line.startswith("start-memory="))
                lines = [line for line in lines if not line.startswith("start-memory=")]
                memory = [line for line in lines if line.startswith(("anon-cap-mb=", "peak-anon-mb="))]
                state.memory.append({k: int(v) for k, _, v in (line.strip().partition("=") for line in memory)})
                state.completed.append("".join(line for line in lines if line not in memory))
                completion = {"accepted": True}
                if state.complete_applied is not None:
                    completion["applied"] = state.complete_applied
                return self.reply(200, json.dumps(completion))
            if self.path.endswith("/heartbeat"):
                state.heartbeats.append(json.loads(body))
                if state.lease_lost:
                    return self.reply(409)
            self.reply(200, '{"lease_s": 3}')

        def do_PUT(self) -> None:
            state.protection.append(json.loads(self.body()))
            if state.protection_answering is not None:
                state.protection_answering()
            if state.protection_reply is None:
                self.close_connection = True
                return
            self.reply(state.protection_status, json.dumps(state.protection_reply))

        def log_message(self, format: str, *args: object) -> None:
            pass

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    state.url = f"http://127.0.0.1:{httpd.server_address[1]}"
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    try:
        yield state
    finally:
        httpd.shutdown()
