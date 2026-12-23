import json
import signal
import subprocess
import tempfile


def timed_out(_signum, _frame):
    raise TimeoutError("run-theory did not finish")


def stream_run(command, *, control=False, react=None, early=(), on_start=None, env=None, cwd=None):
    with tempfile.TemporaryFile(mode="w+") as diagnostics:
        controlled = control or react is not None or bool(early) or on_start is not None
        command = list(command)
        if controlled:
            command.extend(("--control-fd", "0"))
        process = subprocess.Popen(command, stdin=subprocess.PIPE if controlled else None,
                                   stdout=subprocess.PIPE, stderr=diagnostics, text=True, env=env, cwd=cwd)
        def send(type, **fields):
            process.stdin.write(json.dumps({"type": type, **fields}) + "\n")
            process.stdin.flush()
        events = []
        previous = signal.signal(signal.SIGALRM, timed_out)
        try:
            signal.alarm(90)
            for type, fields in early:
                send(type, **fields)
            if on_start is not None:
                on_start(process, send)
            for line in process.stdout:
                events.append(json.loads(line))
                if react is not None:
                    react(events[-1], send)
            code = process.wait(timeout=5)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, previous)
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
            process.stdout.close()
            if process.stdin is not None:
                process.stdin.close()
        diagnostics.seek(0)
        return code, events, diagnostics.read()
