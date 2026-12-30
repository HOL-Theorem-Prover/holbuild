"""Exercise the reference client against two separate coordinator origins."""

import base64
import json
import os
import signal
import subprocess
import sys
import threading
from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BINARY, WORK = sys.argv[1], Path(sys.argv[2])
ID = "d8134211-1a4a-4b42-8a5d-8e0eb2962bff"
PAYLOAD = b"first\x00\xff\n"
SUBMIT_TIMING = {"turn_ms": 1, "write_ms": 2, "commit_ms": 3, "producers_ms": 4}
TOKEN = "Bearer fixture"

requests = []
state = {"mode": "ok", "follow": 0}
following = threading.Event()
cancelled = threading.Event()


@contextmanager
def server(handler):
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as instance:
        thread = threading.Thread(target=instance.serve_forever)
        thread.start()
        try:
            yield f"http://127.0.0.1:{instance.server_port}"
        finally:
            instance.shutdown()
            thread.join()


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, body=b"", **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        requests.append((self.path, self.headers.get("Authorization")))
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == f"/v1/calls/{ID}/cancel":
            cancelled.set()
            self.answer(200, b'{"type":"tail","cursor":1,"state":"cancelled"}')
        elif state["mode"] == "redirect":
            self.answer(307, Location=state["second"] + self.path)
        else:
            reply = {"call_id": ID}
            # A retry that joins a committed call, and an older coordinator, send no timing.
            if state["mode"] != "joined":
                reply["timing"] = SUBMIT_TIMING
            self.answer(201, json.dumps(reply).encode())

    def do_GET(self):
        requests.append((self.path, self.headers.get("Authorization")))
        if state["mode"] in ("unavailable", "module-unavailable", "unavailable-detail", "unavailable-empty"):
            tail = {"type": "tail", "cursor": 0, "state": "failed", "outcome": "unavailable"}
            details = {
                "module-unavailable": "call file left the cache: FleetTest.pmo",
                "unavailable-detail": "timed out waiting for edit probe points",
                "unavailable-empty": "",
            }
            if state["mode"] in details:
                tail["detail"] = details[state["mode"]]
            self.answer(200, json.dumps(tail).encode() + b"\n")
            return
        if state["mode"] in ("failed", "legacy-failed"):
            tail = {"type": "tail", "cursor": 0, "state": "failed", "outcome": "failed"}
            if state["mode"] == "failed":
                tail["detail"] = 'HOL exited before the solver finished\r\n\x1b[31mwrapper: could not start "HOL" λ\x1b[0m'
            self.answer(200, json.dumps(tail, ensure_ascii=False).encode() + b"\n")
            return
        if state["mode"] == "collected":
            self.answer(200, b'{"type":"tail","cursor":1,"state":"done","collected":true}\n')
            return
        state["follow"] += 1
        frame = json.dumps({
            "type": "frame", "cursor": 1,
            "frame": {"kind": "candidate", "content": base64.b64encode(PAYLOAD).decode()},
        }).encode()
        if state["mode"] == "interrupt":
            if state["follow"] == 1:
                self.answer(200, frame + b'\n')
            else:
                self.answer(200)
                following.set()
                cancelled.wait(15)
        elif state["mode"] == "malformed" and state["follow"] == 1:
            self.answer(200, frame + b'\n{"unreadable": true}\n' + frame.replace(b'"cursor": 1', b'"cursor": 2') + b'\n')
        elif state["follow"] == 1:
            # The stream stops after complete frame 1 and halfway through frame 2.
            self.answer(200, frame + b'\n{"type": "fr')
        else:
            self.answer(200, b'{"type":"tail","cursor":1,"state":"done","outcome":"on_host"}\n')


class OtherOrigin(Handler):
    def do_POST(self):
        requests.append(("wrong origin", self.headers.get("Authorization")))
        self.answer(404)


temp = WORK / "http-tmp"
temp.mkdir()


def call(*args, curl_command=False):
    env = {**os.environ, "HOLBUILD_TEST_RETRY_DELAYS": "0,0", "HOLBUILD_REMOTE_EXEC_CURL_CONFIG": "/nonexistent",
           "TMPDIR": str(temp)}
    if curl_command:
        env["HOLBUILD_TEST_LIBCURL_NO_ASYNCHDNS"] = "1"
    return [BINARY, "call", *args, f"--request={WORK / 'request'}", "--results", str(WORK / "results")], env


def run(*args, curl_command=False):
    argv, env = call(*args, curl_command=curl_command)
    return subprocess.run(
        argv,
        env=env,
        capture_output=True,
        check=False,
        timeout=15,
    )


digest = "a" * 64
family = sha256(
    f"holbuild-probe-points-v1\ndeps={digest}\nfile={digest}\nruntime={digest}\n".encode()
).hexdigest()
(WORK / "request").write_text(
    f"holbuild-call-request-v1\nhandle=holbuild probe-point\tfile={digest}\tdeps={digest}"
    f"\truntime={digest}\tfamily=probe-{family}\tstate=saved\tpoint={digest}\tgen={digest}\n"
    f"file={digest}\ndeps={digest}\nentry=Solver.run\narguments={digest}\ninvocation=client-test\n"
)
config = WORK / "headers\r\x01"
record = WORK / "record"
build_record = ("--build-record", str(record))
with server(Handler) as coordinator, server(OtherOrigin) as other:
    state["second"] = other
    config.write_text(f'header = "Authorization: {TOKEN}"\n')
    record.write_text(json.dumps({
        "actions": [{"call_coordinator": other, "call_curl_config": "/nonexistent"}],
        "call_coordinator": coordinator,
        "call_curl_config": str(config),
    }))

    for mode, curl_command in (("ok", False), ("ok", True), ("joined", False), ("malformed", False)):
        requests.clear()
        state["mode"] = mode
        state["follow"] = 0
        response = run("--remote-exec", coordinator.replace("http://", "HTTP://", 1),
                       *build_record, curl_command=curl_command)
        assert response.returncode == 0, response.stderr.decode()
        assert (WORK / "results").read_bytes() == (
            b"invocation 11\nclient-testcandidate 8\n" + PAYLOAD + b"status 9\ncompleted"
        )
        assert requests == [
            ("/v1/calls", TOKEN), (f"/v1/calls/{ID}/follow?cursor=0", TOKEN),
            (f"/v1/calls/{ID}/follow?cursor=1", TOKEN),
        ]
        summary = json.loads((WORK / "results.command.json").read_bytes())
        assert summary["call_id"] == ID and summary["call_cursor"] == 1
        assert summary.get("call_submit_timing") == (None if mode == "joined" else SUBMIT_TIMING)
        assert "call-submit" in {phase["name"] for phase in summary["client_phases"]}
        assert not list(temp.iterdir())

    state["mode"] = "interrupt"
    for curl_command, sig, reason in (
        (False, signal.SIGINT, b"interrupted"),
        (True, signal.SIGTERM, b"cancelled"),
    ):
        requests.clear()
        following.clear()
        cancelled.clear()
        state["follow"] = 0
        argv, env = call(*build_record, curl_command=curl_command)
        argv[0] = env.get("REAL_HOLBUILD_BIN", argv[0])
        override = WORK / "interrupted-command.json"
        override.unlink(missing_ok=True)
        env["HOLBUILD_COMMAND_RECORD"] = str(override)
        with subprocess.Popen(
            ["sh", "-c", 'export HOLBUILD_COMMAND_RECORD_PID=$$; exec "$@"', "call", *argv],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        ) as process:
            try:
                assert following.wait(10), requests
                os.killpg(process.pid, sig)
                _, err = process.communicate(timeout=10)
                assert process.returncode == 1, err
            finally:
                cancelled.set()
                if process.poll() is None:
                    process.kill()
        assert requests[-1] == (f"/v1/calls/{ID}/cancel", TOKEN)
        summary = json.loads(override.read_bytes())
        assert summary["call_id"] == ID and summary["call_cursor"] == 1
        assert (WORK / "results").read_bytes() == (
            b"invocation 11\nclient-testcandidate 8\n" + PAYLOAD + b"status %d\n" % len(reason) + reason
        )
        assert not list(temp.iterdir())

    for mode, expected in [
        ("unavailable", b"unavailable the saved state or a required input is unavailable"),
        ("module-unavailable", b"unavailable call file left the cache: FleetTest.pmo"),
        ("unavailable-detail", b"unavailable timed out waiting for edit probe points"),
        ("unavailable-empty", b"unavailable the saved state or a required input is unavailable"),
        ("failed", 'failed HOL exited before the solver finished\r\n\x1b[31mwrapper: could not start "HOL" λ\x1b[0m'.encode()),
        ("legacy-failed", b"failed the fleet solver did not finish"),
        ("collected", b"did not return all result frames"),
    ]:
        requests.clear()
        state["mode"] = mode
        response = run(*build_record)
        assert response.returncode != 0 and expected in response.stderr, response.stderr.decode()
        assert requests == [("/v1/calls", TOKEN), (f"/v1/calls/{ID}/follow?cursor=0", TOKEN)]
        result = (WORK / "results").read_bytes()
        status = b"failed the call coordinator " + expected if mode == "collected" else expected
        assert result == b"invocation 11\nclient-teststatus %d\n" % len(status) + status
        assert not list(temp.iterdir())
        summary = json.loads((WORK / "results.command.json").read_bytes())
        assert summary["local_hol_starts"] == 0

    requests.clear()
    results = WORK / "results"
    results.unlink()
    results.hardlink_to(config)
    response = run(*build_record)
    assert response.returncode != 0 and b"separate files" in response.stderr
    assert config.read_text() == f'header = "Authorization: {TOKEN}"\n'
    assert not requests
    results.unlink()

    requests.clear()
    response = run(*build_record, "--remote-exec", other)
    assert response.returncode != 0 and b"differs from the build command record" in response.stderr
    assert not requests

    state["mode"] = "redirect"
    for curl_command in (False, True):
        requests.clear()
        response = run(*build_record, curl_command=curl_command)
        assert response.returncode != 0 and b"HTTP 307" in response.stderr, response.stderr.decode()
        assert requests == [("/v1/calls", TOKEN)]
        result = (WORK / "results").read_bytes()
        status = b"failed the call coordinator rejected the request (HTTP 307)"
        assert result == b"invocation 11\nclient-teststatus %d\n" % len(status) + status

    for invalid in ('location\n', 'header = "@/elsewhere"\n'):
        config.write_text(invalid)
        requests.clear()
        response = run(*build_record)
        assert response.returncode != 0 and b"regular file of header lines" in response.stderr
        assert not requests
    config.unlink()
    os.mkfifo(config)
    response = run(*build_record)
    assert response.returncode != 0 and b"regular file of header lines" in response.stderr
    assert not requests
