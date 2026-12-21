"""Run preparation in a group that cannot outlive the worker's control pipe."""

import os
import signal
import sys


def main() -> None:
    lease_fd = int(sys.argv[1])
    command = sys.argv[2:]
    if os.fork() == 0:
        os.close(lease_fd)
        try:
            os.read(0, 1)
        finally:
            os.killpg(os.getpgrp(), signal.SIGKILL)
    with open(os.devnull, "rb") as input_file:
        os.dup2(input_file.fileno(), 0)
    os.execv(command[0], command)


if __name__ == "__main__":
    main()
