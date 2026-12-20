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
import signal
import subprocess
import sys
import time
import unittest

holbuild, coordinator, cache_url, state_arg, project = sys.argv[1:]
state = Path(state_arg)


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
            {"type": "action", "input_key": "a", "theory": "interrupt:ATheory",
             "state": "done", "rebuilt": 1, "log_sha256": "a" * 64},
            {"type": "action", "input_key": "c", "theory": "interrupt:CTheory",
             "state": "done", "rebuilt": 0, "log_sha256": "c" * 64},
            {"type": "action", "input_key": "b", "theory": "interrupt:BTheory", "state": "running"},
        ]
        for sig, keep in [(signal.SIGINT, False), (signal.SIGTERM, True)]:
            with self.subTest(signal=sig, keep=keep):
                batch = f"completed-{sig.name}"
                (state / f"{batch}.batch").write_text("action a - - interrupt:ATheory\n")
                (state / f"{batch}.events").write_text("".join(json.dumps(event) + "\n" for event in events))
                (state / f"{batch}.hang").touch()
                env = dict(os.environ, HOLBUILD_KEEP_BATCH_ON_INTERRUPT=str(int(keep)))
                args = [holbuild, "--remote-cache", cache_url, "build", "--remote-exec", coordinator, "--remote-only",
                        "--attach", batch, "ATheory"]
                output_path = state / f"{batch}.log"
                with output_path.open("w") as output_file, subprocess.Popen(
                    args, cwd=project, env=env, start_new_session=True,
                    stdout=output_file, stderr=subprocess.STDOUT,
                ) as child:
                    try:
                        deadline = time.monotonic() + 30
                        while "holbuild: remote interrupt:BTheory: running\n" not in output_path.read_text():
                            if child.poll() is not None or time.monotonic() >= deadline:
                                self.fail(f"the client did not observe the actions\n{output_path.read_text()}")
                            time.sleep(0.01)
                        child.send_signal(sig)
                        child.wait(timeout=10)
                    finally:
                        if child.poll() is None:
                            os.killpg(child.pid, signal.SIGKILL)
                            child.wait()
                output = output_path.read_text()
                self.assertEqual(child.returncode, 1, output)
                self.assertIn("holbuild: remote interrupt:ATheory: done\n", output)
                self.assertIn("holbuild: remote interrupt:CTheory: cached\n", output)
                warnings = [line for line in output.splitlines() if "could not fetch the remote build log" in line]
                self.assertEqual(len(warnings), 1, output)
                self.assertIn("for interrupt:ATheory (interrupted", warnings[0])
                self.assertIn("holbuild: interrupted\n", output)
                self.assertEqual(f"holbuild: cancelled remote batch {batch}\n" in output, not keep, output)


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
