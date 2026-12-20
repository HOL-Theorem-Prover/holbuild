#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

state=$tmpdir/coordinator
project=$tmpdir/project
mkdir -p "$state"
use_case_cache "$tmpdir/cache"
write_simple_project "$project" interrupt
write_action_theorem "$project" A bool a_thm 'simp[]'
touch "$state/hang" "$state/requests.log"
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
start_stub_coordinator "$state" /bin/false

python3 - "$1" "$coordinator" "$remote_url" "$state" "$project" <<'PY'
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time
import unittest

holbuild, coordinator, cache_url, state_arg, project = sys.argv[1:]
state = Path(state_arg)
recorded_config = state / "recorded-curl.conf"
recorded_config.write_text('header = "Authorization: Bearer stub-token"\n')


def completion(key: str, rebuilt: int) -> dict[str, str | int]:
    return {"type": "action", "input_key": key, "theory": f"interrupt:{key.upper()}Theory",
            "state": "done", "rebuilt": rebuilt, "log_sha256": key * 64}


def recorded_attach(batch: str, events: list[dict[str, str | int]], *, json_mode: bool = False) -> list[str]:
    (state / f"{batch}.batch").write_text("action a - - interrupt:ATheory\n")
    (state / f"{batch}.events").write_text("".join(json.dumps(event) + "\n" for event in events))
    (state / f"{batch}.hang").touch()
    return [holbuild, "--remote-cache", cache_url, "build", *(["--json"] if json_mode else []),
            "--remote-exec", coordinator, "--remote-only", "--attach", batch, "ATheory"]


class CancelInterruptTest(unittest.TestCase):
    def wait_for_request(self, request: str, child: subprocess.Popen[str]) -> None:
        deadline = time.monotonic() + 30
        while request not in (state / "requests.log").read_text().splitlines():
            if child.poll() is not None:
                output, _ = child.communicate()
                self.fail(f"missing coordinator request {request}\n{output}")
            if time.monotonic() >= deadline:
                self.fail(f"missing coordinator request {request}")
            time.sleep(0.01)

    def test_group_interrupt_during_cancel(self) -> None:
        config = state / "curl.conf"
        gate = state / "cancel-gate"
        agents = ["curl"] if os.environ.get("HOLBUILD_TEST_LIBCURL") else ["libcurl", "curl"]
        for agent in agents:
            with self.subTest(agent=agent):
                batch = f"cancel-{agent}"
                (state / f"{batch}.batch").write_text("action key - - interrupt:ATheory\n")
                options = 'header = "Authorization: Bearer stub-token"\n'
                if agent == "curl":
                    options += 'connect-timeout = 10\n'
                config.write_text(options)
                path = f"/v1/batches/{batch}"
                env = os.environ.copy()
                env.update(HOLBUILD_REMOTE_EXEC_CURL_CONFIG=str(config),
                           HOLBUILD_KEEP_BATCH_ON_INTERRUPT="0", HOLBUILD_TEST_RETRY_DELAYS="5,5")
                args = [holbuild, "--remote-cache", cache_url, "build", "--remote-exec", coordinator, "--remote-only",
                        "--attach", batch, "ATheory"]
                gate.touch()
                with subprocess.Popen(args, cwd=project, env=env, start_new_session=True,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as child:
                    try:
                        self.wait_for_request(f"GET {path}/events Bearer stub-token", child)
                        os.kill(child.pid, signal.SIGINT)
                        self.wait_for_request(f"POST {path}/cancel Bearer stub-token", child)
                        os.killpg(child.pid, signal.SIGINT)
                        gate.unlink()
                        output, _ = child.communicate(timeout=10)
                    finally:
                        gate.unlink(missing_ok=True)
                        if child.poll() is None:
                            os.killpg(child.pid, signal.SIGKILL)
                            child.communicate()
                self.assertEqual(child.returncode, 1, output)
                self.assertIn(f"holbuild: cancelled remote batch {batch}\n", output)
                self.assertIn("holbuild: interrupted\n", output)
                prefix = f"POST {path}/cancel "
                cancel_agents = [line.removeprefix(prefix) for line in (state / "agents.log").read_text().splitlines()
                                 if line.startswith(prefix)]
                self.assertEqual(len(cancel_agents), 1, cancel_agents)
                self.assertEqual(cancel_agents[0].startswith("curl/"), agent == "curl", cancel_agents)

    def test_interrupt_after_completion(self) -> None:
        events = [
            completion("a", rebuilt=1),
            completion("c", rebuilt=0),
            {"type": "action", "input_key": "b", "theory": "interrupt:BTheory", "state": "running"},
        ]
        for sig, keep in [(signal.SIGINT, False), (signal.SIGTERM, True)]:
            with self.subTest(signal=sig, keep=keep):
                batch = f"completed-{sig.name}"
                args = recorded_attach(batch, events)
                env = dict(os.environ, HOLBUILD_KEEP_BATCH_ON_INTERRUPT=str(int(keep)),
                           HOLBUILD_REMOTE_EXEC_CURL_CONFIG=str(recorded_config))
                late_completion = not keep and not os.environ.get("HOLBUILD_TEST_LIBCURL")
                gate = state / "cancel-gate"
                if late_completion:
                    gate.touch()
                output_path = state / f"{batch}.log"
                with output_path.open("w") as output_file, subprocess.Popen(
                    args, cwd=project, env=env, start_new_session=True,
                    stdout=output_file, stderr=subprocess.STDOUT,
                ) as child:
                    try:
                        self.wait_for_line(output_path, "holbuild: remote interrupt:BTheory: running", child, 30)
                        child.send_signal(sig)
                        if late_completion:
                            self.wait_for_line(state / "requests.log",
                                               f"POST /v1/batches/{batch}/cancel Bearer stub-token", child, 5)
                            late = state / f"{batch}.late-events"
                            staged = late.with_suffix(".tmp")
                            staged.write_text(json.dumps(completion("b", rebuilt=1)) + "\n")
                            staged.replace(late)
                            self.wait_for_line(output_path, "holbuild: remote interrupt:BTheory: done", child, 4)
                            gate.unlink()
                        child.wait(timeout=10)
                    finally:
                        gate.unlink(missing_ok=True)
                        if child.poll() is None:
                            os.killpg(child.pid, signal.SIGKILL)
                            child.wait()
                output = output_path.read_text()
                self.assertEqual(child.returncode, 1, output)
                self.assertIn("holbuild: remote interrupt:ATheory: done\n", output)
                self.assertIn("holbuild: remote interrupt:CTheory: cached\n", output)
                warnings = [line for line in output.splitlines() if "could not fetch the remote build log" in line]
                names = ["ATheory", "BTheory"] if late_completion else ["ATheory"]
                self.assertCountEqual(warnings, [
                    f"holbuild: warning: could not fetch the remote build log for interrupt:{name} "
                    "(interrupted before log recovery finished)" for name in names
                ], output)
                self.assertIn("holbuild: interrupted\n", output)
                self.assertEqual(f"holbuild: cancelled remote batch {batch}\n" in output, not keep, output)

    def wait_for_line(self, path: Path, line: str, child: subprocess.Popen[bytes], timeout: int) -> None:
        deadline = time.monotonic() + timeout
        while line not in path.read_text().splitlines():
            if child.poll() is not None or time.monotonic() >= deadline:
                self.fail(f"missing {line!r} in {path.name}\n{path.read_text()}")
            time.sleep(0.01)

    def test_cancel_with_closed_json_output(self) -> None:
        batch = "closed-json-output"
        args = recorded_attach(batch, [completion("a", rebuilt=1)], json_mode=True)
        env = dict(os.environ, HOLBUILD_KEEP_BATCH_ON_INTERRUPT="0",
                   HOLBUILD_REMOTE_EXEC_CURL_CONFIG=str(recorded_config))
        with subprocess.Popen(args, cwd=project, env=env, start_new_session=True,
                              stdout=subprocess.PIPE, bufsize=0) as child:
            assert child.stdout is not None
            try:
                seen = bytearray()
                deadline = time.monotonic() + 30
                while b"holbuild: remote interrupt:ATheory: done" not in seen:
                    ready, _, _ = select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))
                    chunk = child.stdout.read(4096) if ready else b""
                    self.assertTrue(chunk, seen)
                    seen.extend(chunk)
                child.stdout.close()
                child.send_signal(signal.SIGINT)
                child.wait(timeout=10)
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
        self.assertEqual(child.returncode, 1)
        self.assertIn(f"POST /v1/batches/{batch}/cancel Bearer stub-token",
                      (state / "requests.log").read_text().splitlines())


unittest.main(argv=[sys.argv[0]])
PY

if [[ -z ${HOLBUILD_TEST_LIBCURL:-} ]]; then
  echo 'action key - - interrupt:ATheory' > "$state/cancel-busy.batch"
  (
    cd "${HOLBUILD_ROOT:-$SCRIPT_DIR/../../..}"
    HOLBUILD_CANCEL_TEST_URL=$coordinator HOLBUILD_CANCEL_TEST_STATE=$state \
      HOLBUILD_KEEP_BATCH_ON_INTERRUPT=0 \
      timeout 25 "${HOLBUILD_POLY:-poly}" --script "$SCRIPT_DIR/cancel-busy.sml"
  ) > "$tmpdir/busy.log" 2>&1 || { cat "$tmpdir/busy.log" >&2; exit 1; }
  require_grep '^holbuild: cancelled remote batch cancel-busy$' "$tmpdir/busy.log"
  require_grep '^POST /v1/batches/cancel-busy/cancel curl/' "$state/agents.log"
fi
