#!/usr/bin/env python3
"""Hold the shared Mac benchmark lock for exactly one subprocess."""
import fcntl
import subprocess
import sys

with open("/tmp/shotprompt-mac-speed-3628523e.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    sys.exit(subprocess.call(sys.argv[1:], pass_fds=(lock.fileno(),)))
