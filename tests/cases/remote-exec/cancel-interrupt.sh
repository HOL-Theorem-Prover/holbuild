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
