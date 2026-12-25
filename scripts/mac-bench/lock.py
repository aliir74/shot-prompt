#!/usr/bin/env python3
"""Hold the shared Mac benchmark lock for exactly one subprocess."""
import fcntl
import subprocess
import sys


def locked(*cmd, **kwargs):
    # The timeout belongs to the child. A different build can hold the
    # lock longer than a full trial without using any of its time budget.
    with open("/tmp/shotprompt-mac-speed-3628523e.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return subprocess.run(cmd, pass_fds=(lock.fileno(),), check=True, **kwargs)


if __name__ == "__main__":
    try:
        locked(*sys.argv[1:])
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
