"""Exercise the reference client against two separate coordinator origins."""

import base64
import json
import os
import shutil
import socket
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
TOKEN = "Bearer fixture"

requests = []
state = {"mode": "ok", "follow": 0}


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
        self.rfile.read(int(self.headers["Content-Length"]))
        if state["mode"] == "redirect":
            self.answer(307, Location=state["second"] + self.path)
        else:
            self.answer(201, json.dumps({"call_id": ID}).encode())

    def do_GET(self):
        requests.append((self.path, self.headers.get("Authorization")))
        if state["mode"] == "unavailable":
            self.answer(200, b'{"type":"tail","cursor":0,"state":"failed","outcome":"unavailable"}\n')
            return
        if state["mode"] == "collected":
            self.answer(200, b'{"type":"tail","cursor":1,"state":"done","collected":true}\n')
            return
        state["follow"] += 1
        if state["follow"] == 1:
            # The stream stops after complete frame 1 and halfway through frame 2.
            self.answer(200, json.dumps({
                "type": "frame", "cursor": 1,
                "frame": {"kind": "candidate", "content": base64.b64encode(PAYLOAD).decode()},
            }).encode() + b'\n{"type": "fr')
        else:
            self.answer(200, b'{"type":"tail","cursor":1,"state":"done","outcome":"on_host"}\n')


class OtherOrigin(Handler):
    def do_POST(self):
        requests.append(("wrong origin", self.headers.get("Authorization")))
        self.answer(404)


def run(*args):
    return subprocess.run(
        [BINARY, "call", f"--request={WORK / 'request'}", "--results", str(WORK / "results"), *args],
        env={**os.environ, "HOLBUILD_TEST_RETRY_DELAYS": "0,0", "HOLBUILD_REMOTE_EXEC_CURL_CONFIG": "/nonexistent"},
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

    response = run(*build_record)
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

    for mode, expected in [
        ("unavailable", b"unavailable the saved generation is absent"),
        ("collected", b"did not return all result frames"),
    ]:
        requests.clear()
        state["mode"] = mode
        response = run(*build_record)
        assert response.returncode != 0 and expected in response.stderr, response.stderr.decode()
        assert requests == [("/v1/calls", TOKEN), (f"/v1/calls/{ID}/follow?cursor=0", TOKEN)]
        result = (WORK / "results").read_bytes()
        assert b"candidate" not in result and b"completed" not in result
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
    response = run(*build_record)
    assert response.returncode != 0 and b"HTTP 307" in response.stderr, response.stderr.decode()
    assert requests == [("/v1/calls", TOKEN)]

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


class MissingGeneration(Handler):
    def do_GET(self):
        requests.append((self.path, self.headers.get("Authorization")))
        self.answer(404)


# The worker has no matching local or remote generation. Its driver must return
# unavailable before looking up a runtime or asking the worker to admit HOL.
missing = WORK / "missing"
missing.mkdir()
shutil.copyfile(WORK / "request", missing / "request")
requests.clear()
with server(MissingGeneration) as cache, socket.socket(socket.AF_UNIX) as listener:
    # Bind before forking so the driver can connect as soon as it starts.
    current = Path.cwd()
    os.chdir(missing)
    try:
        listener.bind("bridge")
    finally:
        os.chdir(current)
    listener.listen(1)
    listener.settimeout(10)
    with subprocess.Popen(
        [BINARY, "--remote-cache", cache, "exec-call", digest, ID],
        cwd=missing,
        env={**os.environ, "HOLBUILD_CACHE": str(missing / "cache")},
    ) as worker:
        try:
            with listener.accept()[0] as peer, peer.makefile("rb") as stream:
                peer.settimeout(10)
                tag, size = stream.readline().split()
                assert tag == b"family" and stream.read(int(size)) == ("probe-" + family).encode()
                peer.sendall(b"A")
                tag, size = stream.readline().split()
                assert tag == b"status" and stream.read(int(size)) == b"unavailable the saved generation is absent"
                peer.sendall(b"A")
                assert stream.read() == b""
            assert worker.wait(timeout=10) == 0
        finally:
            if worker.poll() is None:
                worker.kill()
    assert requests and all(path.startswith("/ac/") for path, _ in requests), requests
