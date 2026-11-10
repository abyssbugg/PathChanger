#!/usr/bin/env python3
"""Out-of-process harness that drives the r6 test-lock run() so a test can SIGKILL
or signal the PARENT at a chosen handshake boundary.

It is launched as its own subprocess by test_r6_harness.py with ISOLATED lock
files. A requested boundary installs an in-process hook (monkeypatch in THIS
harness process only -- never the committed module) that opens a timed "window":
it touches a window marker and sleeps, giving the test a deterministic interval in
which to kill/signal the harness. The child command reads the handshake fd and
records whether it was armed (did "work") or aborted on EOF.

argv: <module_path> <state_dir> <boundary> <child_mode> <markers_dir> <wait>
  boundary   : none | pre_popen | pre_write | pre_arm
  child_mode : abort_or_work | survive
  wait       : "none" or a float (seconds) for Args.wait
Env HARNESS_WINDOW overrides the window seconds (default 3).
"""

import importlib.util
import os
import sys
import time


def load_module(module_path):
    spec = importlib.util.spec_from_file_location("test_lock_r6_harness", module_path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


CHILD_CODE = (
    "import os,sys\n"
    "fd=int(os.environ['TEST_LOCK_READY_FD'])\n"
    "mode,work,abort,cpid=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]\n"
    "b=os.read(fd,1)\n"
    "open(cpid,'w').write(str(os.getpid()))\n"
    "if b==b'1':\n"
    "    open(work,'w').write('work')\n"
    "    if mode=='survive':\n"
    "        import time; time.sleep(60)\n"
    "    sys.exit(0)\n"
    "open(abort,'w').write('abort')\n"
    "sys.exit(7)\n"
)


class Args:
    def __init__(self, command, wait, owner):
        self.command = command
        self.wait = wait
        self.owner = owner


def main():
    module_path, state_dir, boundary, child_mode, md, wait_s = sys.argv[1:7]
    wait = None if wait_s == "none" else float(wait_s)
    window_secs = float(os.environ.get("HARNESS_WINDOW", "3"))

    tl = load_module(module_path)
    tl.STATE_DIR = state_dir
    tl.LOCK_PATH = os.path.join(state_dir, "test.lock")
    tl.DESCENDANTS_LOCK_PATH = os.path.join(state_dir, "descendants.lock")
    tl.OFD_GATE_MARKER_PATH = os.path.join(state_dir, "ofd-gate.json")

    window_open = os.path.join(md, "window_open")
    work = os.path.join(md, "work")
    abort = os.path.join(md, "abort")
    cpid = os.path.join(md, "childpid")

    def open_window():
        with open(window_open, "w") as handle:
            handle.write("1")
        time.sleep(window_secs)

    if boundary == "pre_popen":
        real_popen = tl.subprocess.Popen

        def popen(*a, **k):
            open_window()
            return real_popen(*a, **k)

        tl.subprocess.Popen = popen
    elif boundary == "pre_write":
        real_ps = tl.process_start
        fired = {"done": False}

        def ps(pid):
            value = real_ps(pid)
            if not fired["done"]:
                fired["done"] = True
                open_window()
            return value

        tl.process_start = ps
    elif boundary == "pre_arm":
        real_wr = tl.write_record

        def wr(fd, record):
            real_wr(fd, record)          # durable write happens first
            open_window()                # delay the subsequent arm

        tl.write_record = wr

    cmd = [sys.executable, "-c", CHILD_CODE, child_mode, work, abort, cpid]
    rc = tl.run(Args(cmd, wait, "harness"))
    with open(os.path.join(md, "rc"), "w") as handle:
        handle.write(str(rc))


if __name__ == "__main__":
    main()
