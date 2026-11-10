#!/usr/bin/env python3
"""Mandatory OFD inheritance + process-group topology gate (r6 T17 / G1-G6).

Exercises the EXACT production chain on THROWAWAY files only:

    outer `timeout`  ->  /bin/zsh -f  ->  inner `timeout --foreground`
        ->  /usr/bin/env -i  ->  managed-runtime `python -I` (leaf)

and asserts:

    G1 the inherited descendants.lock fd is open in the leaf python for its whole
       life (verified by lsof -p <leaf> AND an in-process fstat in the leaf);
    G2 flock(descendants.lock, LOCK_EX|NB) from an outside process FAILS while any
       member of the subtree lives (including a hung grandchild);
    G3 that flock SUCCEEDS within a bounded delay after the subtree is killed;
    G4 no link in the chain set CLOEXEC on or closed the inherited fd (implied by
       G1 holding after env -i / python -I / both timeouts / zsh);
    G5 the recorded child_pgid contains the outer timeout, zsh, the inner
       --foreground timeout, AND a spawned grandchild (via ps -g <child_pgid>);
    G6 os.killpg(child_pgid, SIGKILL) terminates a hung grandchild that ignores
       SIGTERM (SIGTERM alone leaves it alive; SIGKILL removes it).

On full pass it writes the adoption marker
~/.local/state/pathchanger/ofd-gate.json {result: "pass", toolchain, passed_at}.
test_lock.py relies on the inherited-OFD lock for GONE ONLY when this marker is
present and its toolchain identity matches the current `timeout` build. G5-G6 are
permanent regression gates: re-run on every toolchain/coreutils upgrade.

This gate touches no app, helper, device, preferences, or the shared test lock.
"""

import json
import os
import signal
import shlex
import subprocess
import sys
import tempfile
import time

STATE_DIR = os.path.expanduser("~/.local/state/pathchanger")
OFD_GATE_MARKER_PATH = os.path.join(STATE_DIR, "ofd-gate.json")
MANAGED_PY = os.path.expanduser(
    "~/Library/Application Support/PathChanger/runtime/location/bin/python3")
OUTER_TIMEOUT_CANDIDATES = ("/opt/homebrew/bin/timeout", "/usr/local/bin/timeout")

LEAF_SOURCE = r'''
import os, sys, subprocess, time
lockfd = int(sys.argv[1]); status = sys.argv[2]; ready = sys.argv[3]; gcmarker = sys.argv[4]
try:
    os.fstat(lockfd); fd_open = 1
except OSError:
    fd_open = 0
# A hung grandchild: ignores SIGTERM, keeps the inherited lock fd open, and stays
# in the chain's process group. /bin/sh+exec keeps one pid; absolute paths because
# env -i wiped PATH.
gc = subprocess.Popen(
    ["/bin/sh", "-c", "trap '' TERM; echo $$ > '%s'; exec /bin/sleep 120" % gcmarker],
    pass_fds=(lockfd,),
)
with open(status, "w") as f:
    f.write("leaf_pid=%d\nfd_open=%d\ngc_pid=%d\n" % (os.getpid(), fd_open, gc.pid))
with open(ready, "w") as f:
    f.write("ready\n")
time.sleep(120)
'''


def _timeout_path():
    for p in OUTER_TIMEOUT_CANDIDATES:
        if os.path.exists(p):
            return p
    return None


def _managed_python():
    return MANAGED_PY if os.path.exists(MANAGED_PY) else sys.executable


def toolchain_identity(timeout_path):
    try:
        out = subprocess.run([timeout_path, "--version"], capture_output=True,
                             text=True, timeout=10).stdout
        first = out.splitlines()[0].strip() if out else ""
        return f"{timeout_path}: {first}"
    except (OSError, subprocess.SubprocessError, IndexError):
        return timeout_path


def _external_flock_free(lock_path):
    """True if an outside process can take LOCK_EX|NB (lock free)."""
    import fcntl
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return True
    except BlockingIOError:
        return False
    finally:
        os.close(fd)


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError as e:
        import errno
        return e.errno == errno.EPERM


def _ps_group_members(pgid):
    done = subprocess.run(["/bin/ps", "-g", str(pgid), "-o", "pid=,command="],
                          capture_output=True, text=True, timeout=10)
    return done.returncode, done.stdout


def run_gate(verbose=True):
    import fcntl
    results = {}
    timeout_path = _timeout_path()
    if timeout_path is None:
        return {"result": "fail", "reason": "no GNU timeout found", "gates": {}}
    py = _managed_python()

    tmp = tempfile.mkdtemp(prefix="ofd-gate-")
    lock_path = os.path.join(tmp, "descendants.lock")
    leaf_path = os.path.join(tmp, "leaf.py")
    status_path = os.path.join(tmp, "status")
    ready_path = os.path.join(tmp, "ready")
    gc_marker = os.path.join(tmp, "gc_pid")
    with open(leaf_path, "w") as f:
        f.write(LEAF_SOURCE)

    lockfd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
    fcntl.flock(lockfd, fcntl.LOCK_EX)
    os.set_inheritable(lockfd, True)

    inner = (f"{shlex.quote(timeout_path)} --foreground --kill-after=5 60 "
             f"/usr/bin/env -i {shlex.quote(py)} -I {shlex.quote(leaf_path)} {lockfd} "
             f"{shlex.quote(status_path)} {shlex.quote(ready_path)} {shlex.quote(gc_marker)}")
    outer = [timeout_path, "--signal=TERM", "--kill-after=10", "60",
             "/bin/zsh", "-fc", inner]

    child = None
    pgid = None
    try:
        child = subprocess.Popen(outer, start_new_session=True, pass_fds=(lockfd,))
        # Capture the group id immediately (session leader: pgid == child.pid), before
        # the child can exit and be reaped.
        try:
            pgid = os.getpgid(child.pid)
        except OSError:
            pgid = child.pid
        os.close(lockfd)  # parent drops its copy; the tree holds the OFD
        lockfd = None

        # Wait for the leaf to signal readiness (bounded).
        deadline = time.monotonic() + 30
        while not os.path.exists(ready_path):
            if time.monotonic() > deadline or child.poll() is not None:
                break
            time.sleep(0.1)

        status = {}
        if os.path.exists(status_path):
            for line in open(status_path):
                if "=" in line:
                    k, v = line.strip().split("=", 1)
                    status[k] = v
        leaf_pid = int(status.get("leaf_pid", "0") or 0)
        gc_pid = int(status.get("gc_pid", "0") or 0)
        # pgid was captured right after Popen (above).

        # G1: in-process fstat (leaf) + external lsof on the leaf's fd.
        g1_fstat = status.get("fd_open") == "1"
        g1_lsof = False
        if leaf_pid:
            lsof = subprocess.run(["/usr/sbin/lsof", "-p", str(leaf_pid)],
                                  capture_output=True, text=True, timeout=15).stdout
            g1_lsof = os.path.basename(lock_path) in lsof or lock_path in lsof
        results["G1"] = bool(g1_fstat and g1_lsof)

        # G2: external flock must FAIL while the tree lives.
        results["G2"] = (not _external_flock_free(lock_path)) and _alive(leaf_pid)

        # G5: ps -g must list outer timeout, zsh, inner timeout, and the grandchild.
        rc, members = _ps_group_members(pgid)
        has_outer = members.count("timeout") >= 1
        has_zsh = "zsh" in members
        has_inner = members.count("timeout") >= 2
        has_gc = ("sleep" in members) or (gc_pid and str(gc_pid) in members)
        results["G5"] = bool(rc == 0 and has_zsh and has_inner and has_gc)
        results["_G5_members"] = members.strip()

        # G6: SIGTERM leaves the hung grandchild alive; SIGKILL removes it.
        g6 = False
        if gc_pid and _alive(gc_pid):
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            time.sleep(1.5)
            survived_term = _alive(gc_pid)
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            # Wait for the group to die.
            d2 = time.monotonic() + 10
            while _alive(gc_pid) and time.monotonic() < d2:
                time.sleep(0.1)
            killed = not _alive(gc_pid)
            g6 = bool(survived_term and killed)
            results["_G6_survived_term"] = survived_term
        results["G6"] = g6

        # G4: implied by G1 holding across env -i / python -I / both timeouts.
        results["G4"] = results["G1"]

        # G3: after the group is killed, the external flock should SUCCEED soon.
        d3 = time.monotonic() + 10
        g3 = False
        while time.monotonic() < d3:
            if _external_flock_free(lock_path):
                g3 = True
                break
            time.sleep(0.1)
        results["G3"] = g3
    finally:
        # Ensure nothing is left running regardless of pass/fail.
        if pgid is not None:
            try:
                os.killpg(pgid, signal.SIGKILL)
            except (ProcessLookupError, OSError):
                pass
        if child is not None:
            try:
                child.wait(timeout=5)
            except Exception:
                pass
        if lockfd is not None:
            try:
                os.close(lockfd)
            except OSError:
                pass
        # Best-effort cleanup of the throwaway temp dir.
        try:
            for name in os.listdir(tmp):
                try:
                    os.unlink(os.path.join(tmp, name))
                except OSError:
                    pass
            os.rmdir(tmp)
        except OSError:
            pass

    gate_keys = ["G1", "G2", "G3", "G4", "G5", "G6"]
    passed = all(results.get(k) for k in gate_keys)
    out = {
        "result": "pass" if passed else "fail",
        "gates": {k: bool(results.get(k)) for k in gate_keys},
        "detail": {k: results[k] for k in results if k.startswith("_")},
        "toolchain": toolchain_identity(timeout_path),
        "passed_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    if verbose:
        print(json.dumps(out, indent=2))
    if passed:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(OFD_GATE_MARKER_PATH, "w") as f:
            json.dump(out, f, indent=2)
    return out


if __name__ == "__main__":
    result = run_gate()
    sys.exit(0 if result["result"] == "pass" else 1)
