#!/usr/bin/env python3
"""Out-of-process adversarial tests (r6 M-A): parent SIGKILL at handshake
boundaries (T2), armed-parent SIGKILL with a surviving descendant (T4), signal
forwarding incl. forward-then-arm ordering (T8), and the step-3 OFD-barrier wait
loop. Each test runs the real run() in a separate harness process with isolated
lock files, then kills/signals that parent and checks the observable invariant.

What the OFD gate (ofd_gate.py, G1-G6) covers, and what it does NOT:
  G1/G4  the descendants.lock fd stays open across outer timeout -> zsh -> inner
         timeout --foreground -> env -i -> python -I (inheritance, no CLOEXEC).
  G2     an outside flock(LOCK_EX|NB) FAILS while any subtree member (incl. a
         grandchild) lives.
  G3     that flock SUCCEEDS shortly after the subtree exits.
  G5     the recorded child_pgid contains outer timeout, zsh, inner timeout, and
         a spawned grandchild (ps -g topology).
  G6     killpg(pgid, SIGKILL) terminates a hung grandchild that ignores SIGTERM.
  The gate does NOT exercise test-lock run()'s own control flow: the launch
  handshake and arm byte, parent death at each handshake boundary, signal
  forwarding / forward-then-arm, or the step-3 descendants-lock wait loop. Those
  are covered HERE (T2/T4/T8/step-3) and in test_r6.py (T1/T10/T12/...).
"""

import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE_PATH = os.path.join(os.path.dirname(HERE), "test_lock.py")
HARNESS = os.path.join(HERE, "harness.py")

import importlib.util
_spec = importlib.util.spec_from_file_location("test_lock_r6_h", MODULE_PATH)
tl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tl)


def _wait_for(path, timeout=15.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.05)
    return False


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError as e:
        import errno
        return e.errno == errno.EPERM


class Args:
    def __init__(self, command, wait=0.0, owner="test"):
        self.command = command
        self.wait = wait
        self.owner = owner


class HarnessBase(unittest.TestCase):
    def setUp(self):
        self.state = tempfile.mkdtemp(prefix="tl-r6-state-")
        self.md = tempfile.mkdtemp(prefix="tl-r6-markers-")
        self._procs = []
        self._cleanup_pids = []
        self._saved = (tl.STATE_DIR, tl.LOCK_PATH, tl.DESCENDANTS_LOCK_PATH,
                       tl.OFD_GATE_MARKER_PATH)
        tl.STATE_DIR = self.state
        tl.LOCK_PATH = os.path.join(self.state, "test.lock")
        tl.DESCENDANTS_LOCK_PATH = os.path.join(self.state, "descendants.lock")
        tl.OFD_GATE_MARKER_PATH = os.path.join(self.state, "ofd-gate.json")

    def tearDown(self):
        (tl.STATE_DIR, tl.LOCK_PATH, tl.DESCENDANTS_LOCK_PATH,
         tl.OFD_GATE_MARKER_PATH) = self._saved
        for pid in self._cleanup_pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        for p in self._procs:
            try:
                p.kill()
            except Exception:
                pass
        for d in (self.md, self.state):
            for name in os.listdir(d):
                try:
                    os.unlink(os.path.join(d, name))
                except OSError:
                    pass
            try:
                os.rmdir(d)
            except OSError:
                pass

    def launch_harness(self, boundary, child_mode="abort_or_work", wait="none",
                       window="3"):
        env = dict(os.environ, HARNESS_WINDOW=window)
        p = subprocess.Popen(
            [sys.executable, HARNESS, MODULE_PATH, self.state, boundary,
             child_mode, self.md, wait], env=env)
        self._procs.append(p)
        return p

    def marker(self, name):
        return os.path.join(self.md, name)

    def read_pid(self, name):
        try:
            with open(self.marker(name)) as f:
                return int(f.read().strip())
        except (OSError, ValueError):
            return None

    def next_acquirer_free(self, wait=5.0):
        """A fresh in-process run() should acquire and complete (FREE path)."""
        return tl.run(Args([sys.executable, "-c", "pass"], wait=wait))


class T2ParentKillBoundaries(HarnessBase):
    """T2: parent SIGKILL at each handshake boundary -> child never does work;
    the next acquirer is correct (FREE)."""

    def _run_boundary(self, boundary):
        p = self.launch_harness(boundary, child_mode="abort_or_work")
        self.assertTrue(_wait_for(self.marker("window_open")),
                        f"{boundary}: window never opened")
        os.kill(p.pid, signal.SIGKILL)       # kill the PARENT mid-boundary
        p.wait(timeout=10)
        time.sleep(1.0)                       # let the orphaned child abort on EOF
        self.assertFalse(os.path.exists(self.marker("work")),
                         f"{boundary}: child must NOT have done work")
        # The next acquirer must proceed (nothing is holding the lock).
        rc = self.next_acquirer_free()
        self.assertEqual(rc, 0, f"{boundary}: next acquirer should be FREE")

    def test_T2_pre_popen(self):
        self._run_boundary("pre_popen")

    def test_T2_pre_write(self):
        self._run_boundary("pre_write")

    def test_T2_pre_arm(self):
        self._run_boundary("pre_arm")


class T4ArmedParentKillSurvivor(HarnessBase):
    """T4: armed child survives parent SIGKILL and keeps the descendants.lock held;
    the next acquirer waits (EX_TEMPFAIL under wait=0) until it exits."""

    def test_T4_armed_survivor_holds_lock(self):
        p = self.launch_harness("none", child_mode="survive")
        self.assertTrue(_wait_for(self.marker("work")), "child never armed/worked")
        child_pid = self.read_pid("childpid")
        self.assertIsNotNone(child_pid)
        self._cleanup_pids.append(child_pid)
        os.kill(p.pid, signal.SIGKILL)        # kill the PARENT; child survives
        p.wait(timeout=10)
        self.assertTrue(_alive(child_pid), "surviving child should still hold the OFD")
        # OFD held by the survivor -> next acquirer (wait=0) gives up BUSY.
        rc = tl.run(Args([sys.executable, "-c", "pass"], wait=0.0))
        self.assertEqual(rc, tl.EX_TEMPFAIL, "survivor must keep the lock unavailable")
        # Once the survivor exits, the lock frees.
        os.kill(child_pid, signal.SIGKILL)
        end = time.monotonic() + 10
        while _alive(child_pid) and time.monotonic() < end:
            time.sleep(0.05)
        rc = self.next_acquirer_free()
        self.assertEqual(rc, 0, "lock should free after the survivor exits")


class T8SignalForwarding(HarnessBase):
    """T8: a signal to the parent during the handshake is forwarded to the child
    group (killpg); the child dies, the later arm EPIPEs, and no work occurs
    (forward-then-arm ordering)."""

    def _run_signal(self, signum):
        p = self.launch_harness("pre_arm", child_mode="abort_or_work")
        self.assertTrue(_wait_for(self.marker("window_open")), "window never opened")
        os.kill(p.pid, signum)                # signal the PARENT during pre-arm window
        p.wait(timeout=15)                    # reap the harness process itself
        time.sleep(0.5)
        self.assertFalse(os.path.exists(self.marker("work")),
                         "forwarded signal must prevent the child from doing work")
        # run()'s own return value (the child's wait status) is recorded by the
        # harness to the rc marker -- p.wait() is the harness's exit, not run()'s.
        self.assertTrue(_wait_for(self.marker("rc"), timeout=5),
                        "harness should record run()'s rc")
        with open(self.marker("rc")) as f:
            run_rc = int(f.read().strip())
        # Child died from the forwarded signal (killed: negative; SIGINT: exit 1),
        # never the armed work path (0). Forward-then-arm cannot revive it.
        self.assertNotEqual(run_rc, 0, "run() should report the child's signalled death")
        rc2 = self.next_acquirer_free()
        self.assertEqual(rc2, 0, "next acquirer should be FREE after forwarding")

    def test_T8_sigterm(self):
        self._run_signal(signal.SIGTERM)

    def test_T8_sigint(self):
        self._run_signal(signal.SIGINT)

    def test_T8_sighup(self):
        self._run_signal(signal.SIGHUP)


class Step3OfdBarrier(HarnessBase):
    """The step-3 descendants-lock wait loop: a separate process holding the OFD
    makes run() wait there; wait=0 -> EX_TEMPFAIL; freeing it lets run() proceed.
    Uses a separate process so flock contends regardless of same-process flock
    semantics."""

    def _spawn_holder(self):
        code = (
            "import fcntl,os,sys,time\n"
            "fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o644)\n"
            "fcntl.flock(fd,fcntl.LOCK_EX)\n"
            "open(sys.argv[2],'w').write('held')\n"
            "time.sleep(60)\n"
        )
        held = self.marker("holder_ready")
        p = subprocess.Popen([sys.executable, "-c", code,
                              tl.DESCENDANTS_LOCK_PATH, held])
        self._procs.append(p)
        self.assertTrue(_wait_for(held), "holder never acquired the descendants lock")
        return p

    def test_step3_barrier_waits_then_proceeds(self):
        holder = self._spawn_holder()
        # EMPTY record -> step 2 is FREE; the barrier is the step-3 descendants lock.
        rc = tl.run(Args([sys.executable, "-c", "pass"], wait=0.0))
        self.assertEqual(rc, tl.EX_TEMPFAIL, "step-3 barrier must block while held")
        holder.kill()
        holder.wait(timeout=10)
        end = time.monotonic() + 10
        while tl.descendants_signal(tl.DESCENDANTS_LOCK_PATH) != "FREE" \
                and time.monotonic() < end:
            time.sleep(0.05)
        rc = self.next_acquirer_free()
        self.assertEqual(rc, 0, "run() should proceed once the barrier frees")


if __name__ == "__main__":
    unittest.main(verbosity=2)
