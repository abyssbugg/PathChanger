#!/usr/bin/env python3
"""Offline adversarial test suite for the r6 test-lock implementation.

Every test uses ISOLATED lock files under a per-test temp dir (the module's
LOCK_PATH / DESCENDANTS_LOCK_PATH / OFD_GATE_MARKER_PATH are redirected), so the
suite never touches the real shared test lock. Dummy `python -c` / `true`
children stand in for real workloads; no device, app, helper, or preference is
involved.

Coverage map to r6 C4 test plan:
  T1  normal completion                      -> test_T1_normal_completion
  T3  short write (deterministic cuts)        -> test_T3_*
  T6  torn/trailing record                    -> test_T6_*
  T7  schema-invalid -> UNKNOWN                -> test_T7_schema_invalid
  T7b LEGACY precedence                        -> test_T7b_legacy_precedence
  T7c LEGACY identity rules                    -> test_T7c_legacy_identity
  T9  C3c predicate Rules 1-6                  -> test_T9_predicate_rules
  T10 exact arm byte b"1"                      -> test_T10_arm_byte
  T11 inspection failure never GONE            -> test_T11_inspection_failure
  T12 contention / orphan wait -> EX_TEMPFAIL  -> test_T12_contention
  T13 status() across states                   -> test_T13_status_states
  T14 mixed-version (LEGACY + failed ps)       -> test_T14_mixed_version
  T15 window/outer-bound assertion             -> test_T15_window_assertion
  T18 Popen failure + fd sentinels             -> test_T18_popen_failure

  T2 / T4 / T8 and the step-3 OFD-barrier wait loop are covered out-of-process in
  test_r6_harness.py (parent SIGKILL at each handshake boundary; armed-parent
  SIGKILL with a surviving descendant; signal forwarding incl. forward-then-arm).
  The OFD gate ofd_gate.py (G1-G6) covers fd inheritance across the exact chain,
  the OFD lock held while any subtree member lives and released after, ps -g group
  topology, and killpg terminating a hung grandchild; it does NOT cover run()'s
  handshake/arm control flow, signal forwarding, or the step-3 wait loop. T16b's
  outer-ceiling step bounding is transaction-side (D18b) and out of scope here.
  M-B (OFD-adopted record_run_live branch) is covered below in AdoptedBranchTests.
"""

import importlib.util
import os
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE_PATH = os.path.join(os.path.dirname(HERE), "test_lock.py")

spec = importlib.util.spec_from_file_location("test_lock_r6", MODULE_PATH)
tl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tl)


class Args:
    def __init__(self, command, wait=0.0, owner="test"):
        self.command = command
        self.wait = wait
        self.owner = owner


def valid_record(**overrides):
    rec = {
        "owner": "test",
        "command": "cmd",
        "cwd": "/tmp",
        "acquired_at": "2026-11-10T00:00:00-08:00",
        "holder_pid": None,
        "holder_started": None,
        "child_pid": 12345,
        "child_started": "Sun Nov  8 11:04:17 2026",
        "child_pgid": 12345,
    }
    rec.update(overrides)
    return rec


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="tl-r6-test-")
        self._saved = (tl.STATE_DIR, tl.LOCK_PATH, tl.DESCENDANTS_LOCK_PATH,
                       tl.OFD_GATE_MARKER_PATH)
        tl.STATE_DIR = self.tmp
        tl.LOCK_PATH = os.path.join(self.tmp, "test.lock")
        tl.DESCENDANTS_LOCK_PATH = os.path.join(self.tmp, "descendants.lock")
        tl.OFD_GATE_MARKER_PATH = os.path.join(self.tmp, "ofd-gate.json")

    def tearDown(self):
        (tl.STATE_DIR, tl.LOCK_PATH, tl.DESCENDANTS_LOCK_PATH,
         tl.OFD_GATE_MARKER_PATH) = self._saved
        for name in os.listdir(self.tmp):
            try:
                os.unlink(os.path.join(self.tmp, name))
            except OSError:
                pass
        try:
            os.rmdir(self.tmp)
        except OSError:
            pass

    def write_lock_bytes(self, data: bytes):
        with open(tl.LOCK_PATH, "wb") as f:
            f.write(data)

    def classify_lock(self):
        fd = os.open(tl.LOCK_PATH, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            return tl.classify_record(fd)
        finally:
            os.close(fd)


class RecordTests(Base):
    def test_T15_window_assertion(self):
        self.assertGreaterEqual(
            tl.REUSE_GUARD_WINDOW_SECONDS,
            tl.OUTER_TOTAL_SECONDS + tl.OUTER_KILL_AFTER_SECONDS + 300)

    def test_T3_short_write_raises_and_tears(self):
        import json
        old = (json.dumps(valid_record(owner="OLD-LONG-OWNER-NAME"), indent=2) + "\n").encode()
        self.write_lock_bytes(old)
        fd = os.open(tl.LOCK_PATH, os.O_RDWR)
        real_write = os.write

        def short_write(wfd, buf):
            return real_write(wfd, buf[: max(1, len(buf) // 2)])  # nonzero partial

        try:
            os.write = short_write
            with self.assertRaises(tl.ShortRecordWrite):
                tl.write_record(fd, valid_record(owner="new"))
        finally:
            os.write = real_write
            os.close(fd)
        with open(tl.LOCK_PATH, "rb") as f:
            torn = f.read()
        self.assertNotEqual(torn, old, "short write must leave a torn file, not the old record")

    def test_T3_classify_cuts_deterministic(self):
        import json
        rec = valid_record()
        buf = (json.dumps(rec, indent=2) + "\n").encode()
        b = buf.rfind(b"}")
        self.assertGreater(b, 0)
        # (a) at-closing-brace cut -> WELLFORMED
        self.write_lock_bytes(buf[: b + 1])
        cls, _ = self.classify_lock()
        self.assertEqual(cls, tl.WELLFORMED)
        # (b) strictly-inside cut -> UNKNOWN
        self.write_lock_bytes(buf[:b])
        cls, _ = self.classify_lock()
        self.assertEqual(cls, tl.UNKNOWN)

    def test_T6_trailing_bytes_and_garbage(self):
        import json
        rec = valid_record()
        good = (json.dumps(rec, indent=2) + "\n").encode()
        self.write_lock_bytes(good + b"TRAILING GARBAGE TAIL")
        cls, _ = self.classify_lock()
        self.assertEqual(cls, tl.WELLFORMED)  # raw_decode ignores trailing bytes
        self.write_lock_bytes(b"this is not json at all")
        cls, _ = self.classify_lock()
        self.assertEqual(cls, tl.UNKNOWN)

    def test_T7_schema_invalid(self):
        import json
        missing = valid_record()
        del missing["owner"]
        self.write_lock_bytes((json.dumps(missing, indent=2) + "\n").encode())
        self.assertEqual(self.classify_lock()[0], tl.UNKNOWN)
        mistyped = valid_record(holder_pid="not-an-int")
        self.write_lock_bytes((json.dumps(mistyped, indent=2) + "\n").encode())
        self.assertEqual(self.classify_lock()[0], tl.UNKNOWN)

    def test_T7b_legacy_precedence(self):
        import json
        legacy = valid_record()
        del legacy["child_pgid"]
        self.write_lock_bytes((json.dumps(legacy, indent=2) + "\n").encode())
        self.assertEqual(self.classify_lock()[0], tl.LEGACY)
        bad_pgid = valid_record(child_pgid="not-an-int")
        self.write_lock_bytes((json.dumps(bad_pgid, indent=2) + "\n").encode())
        self.assertEqual(self.classify_lock()[0], tl.UNKNOWN)

    def test_T6_empty_bootstrap(self):
        self.write_lock_bytes(b"")
        self.assertEqual(self.classify_lock()[0], tl.EMPTY)


class LivenessTests(Base):
    def test_T7c_legacy_identity(self):
        # released
        rec = valid_record(holder_pid=None, child_pid=None)
        self.assertEqual(tl.record_run_live(tl.LEGACY, rec, ofd_adopted=False), tl.FREE)
        # live child_pid (ourselves)
        me = os.getpid()
        rec = valid_record(holder_pid=None, child_pid=me,
                           child_started=tl.process_start(me))
        self.assertEqual(tl.record_run_live(tl.LEGACY, rec, ofd_adopted=False), tl.BUSY)
        # gone child_pid (dead pid, ESRCH)
        rec = valid_record(holder_pid=None, child_pid=2_000_000_000,
                           child_started="Sun Nov  8 11:04:17 2026")
        self.assertEqual(tl.record_run_live(tl.LEGACY, rec, ofd_adopted=False), tl.FREE)
        # identity-check ERROR -> INCONCLUSIVE (never free)
        saved = tl.pid_liveness
        try:
            tl.pid_liveness = lambda pid, started: "error"
            rec = valid_record(holder_pid=None, child_pid=424242,
                               child_started="x")
            self.assertEqual(tl.record_run_live(tl.LEGACY, rec, ofd_adopted=False),
                             tl.INCONCLUSIVE)
        finally:
            tl.pid_liveness = saved

    def _lstart(self, epoch):
        return time.strftime("%a %b %e %H:%M:%S %Y", time.localtime(epoch))

    def test_T9_predicate_rules(self):
        now = time.time()
        # sanity: our lstart strings parse
        self.assertIsNotNone(tl._parse_lstart(self._lstart(now)))

        def runner(rc, out, err):
            return lambda pgid: (rc, out, err)

        # Rule 1: raises
        def boom(pgid):
            raise RuntimeError("ps exploded")
        self.assertEqual(tl.group_predicate(999, now, ps_runner=boom), tl.INCONCLUSIVE)
        # Rule 2: rc not in {0,1}
        self.assertEqual(tl.group_predicate(999, now, ps_runner=runner(2, "", "")),
                         tl.INCONCLUSIVE)
        # Rule 3: nonempty stderr
        self.assertEqual(
            tl.group_predicate(999, now, ps_runner=runner(1, "", "process group too large")),
            tl.INCONCLUSIVE)
        # Rule 4 busy: member in-window
        inwin = f"123 {self._lstart(now)}\n"
        self.assertEqual(tl.group_predicate(999, now, ps_runner=runner(0, inwin, "")),
                         tl.BUSY)
        # Rule 4 gone: member far outside the window
        outside = f"123 {self._lstart(now - 10 * tl.REUSE_GUARD_WINDOW_SECONDS)}\n"
        self.assertEqual(tl.group_predicate(999, now, ps_runner=runner(0, outside, "")),
                         tl.GONE)
        # Rule 5: rc 1 + empty stderr + zero lines
        self.assertEqual(tl.group_predicate(999, now, ps_runner=runner(1, "", "")),
                         tl.GONE)
        # Rule 6 catch-all: rc 0 + empty stderr + zero lines -> INCONCLUSIVE (never GONE)
        self.assertEqual(tl.group_predicate(999, now, ps_runner=runner(0, "", "")),
                         tl.INCONCLUSIVE)

    def test_T11_inspection_failure(self):
        now = time.time()
        for rc, out, err in [(2, "", ""), (0, "", "diag"), (3, "x", "")]:
            self.assertEqual(
                tl.group_predicate(999, now, ps_runner=lambda p, rc=rc, out=out, err=err: (rc, out, err)),
                tl.INCONCLUSIVE)
        # WELLFORMED record + failing ps + OFD not adopted -> INCONCLUSIVE, never FREE
        rec = valid_record()
        verdict = tl.record_run_live(
            tl.WELLFORMED, rec, ofd_adopted=False,
            ps_runner=lambda p: (_ for _ in ()).throw(RuntimeError("boom")))
        self.assertEqual(verdict, tl.INCONCLUSIVE)

    def test_T14_mixed_version(self):
        # LEGACY read by the new tool: PID fallback, safe (gone -> FREE)
        rec = valid_record(holder_pid=None, child_pid=2_000_000_000,
                           child_started="Sun Nov  8 11:04:17 2026")
        del rec["child_pgid"]
        self.assertEqual(tl.record_run_live(tl.LEGACY, rec, ofd_adopted=False), tl.FREE)
        # A failed ps during the fallback window (WELLFORMED, OFD not adopted) is
        # never read as an empty group.
        rec2 = valid_record()
        self.assertEqual(
            tl.record_run_live(tl.WELLFORMED, rec2, ofd_adopted=False,
                               ps_runner=lambda p: (2, "", "")),
            tl.INCONCLUSIVE)


class IntegrationTests(Base):
    def test_T1_normal_completion(self):
        rc = tl.run(Args([sys.executable, "-c", "pass"]))
        self.assertEqual(rc, 0)
        # Lock ends free: released record -> FREE.
        cls, record = self.classify_lock()
        self.assertEqual(tl.record_run_live(cls, record, ofd_adopted=False), tl.FREE)
        # descendants.lock is free afterwards.
        self.assertEqual(tl.descendants_signal(tl.DESCENDANTS_LOCK_PATH), "FREE")

    def test_T10_arm_byte(self):
        marker = os.path.join(self.tmp, "armbyte")
        code = (
            "import os,sys\n"
            "fd=int(os.environ['TEST_LOCK_READY_FD'])\n"
            "b=os.read(fd,1)\n"
            "open(sys.argv[1],'wb').write(b)\n"
        )
        rc = tl.run(Args([sys.executable, "-c", code, marker]))
        self.assertEqual(rc, 0)
        with open(marker, "rb") as f:
            self.assertEqual(f.read(), b"1")  # armed with exactly b"1"

    def test_T12_contention(self):
        import json
        me = os.getpid()
        # A prior orphan: LEGACY record with a LIVE child_pid (ourselves).
        orphan = valid_record(holder_pid=None, child_pid=me,
                              child_started=tl.process_start(me))
        del orphan["child_pgid"]
        self.write_lock_bytes((json.dumps(orphan, indent=2) + "\n").encode())
        rc = tl.run(Args([sys.executable, "-c", "pass"], wait=0.0))
        self.assertEqual(rc, tl.EX_TEMPFAIL)  # busy orphan, wait=0 -> give up
        # Now mark released; the next run proceeds.
        released = valid_record(holder_pid=None, child_pid=None)
        del released["child_pgid"]
        self.write_lock_bytes((json.dumps(released, indent=2) + "\n").encode())
        rc = tl.run(Args([sys.executable, "-c", "pass"], wait=0.0))
        self.assertEqual(rc, 0)

    def test_T13_status_states(self):
        import io, json, contextlib
        # released -> free (0)
        released = valid_record(holder_pid=None, child_pid=None)
        del released["child_pgid"]
        self.write_lock_bytes((json.dumps(released, indent=2) + "\n").encode())
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertEqual(tl.status(), 0)
        self.assertIn("free", buf.getvalue())
        # live orphan -> not free (1)
        me = os.getpid()
        orphan = valid_record(holder_pid=None, child_pid=me,
                              child_started=tl.process_start(me))
        del orphan["child_pgid"]
        self.write_lock_bytes((json.dumps(orphan, indent=2) + "\n").encode())
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertEqual(tl.status(), 1)

    def test_T18_popen_failure(self):
        rc = tl.run(Args(["/nonexistent/path/to/nothing-xyz"]))
        self.assertEqual(rc, 127)  # launch failed, no exception, lock released
        self.assertEqual(tl.descendants_signal(tl.DESCENDANTS_LOCK_PATH), "FREE")
        cls, record = self.classify_lock()
        self.assertEqual(tl.record_run_live(cls, record, ofd_adopted=False), tl.FREE)


class AdoptedBranchTests(Base):
    """M-B: table-driven coverage of the OFD-adopted record_run_live branch for a
    WELLFORMED record, across every (OFD probe, PGID predicate) combination, with
    a stubbed probe and a stubbed group_predicate. Proves that only (FREE, GONE)
    yields FREE and that no inconclusive combination can produce FREE."""

    def test_MB_adopted_table(self):
        rec = valid_record()
        saved = tl.group_predicate
        try:
            table = [
                ("HELD", tl.BUSY, tl.BUSY),
                ("HELD", tl.GONE, tl.BUSY),
                ("HELD", tl.INCONCLUSIVE, tl.BUSY),
                ("FREE", tl.BUSY, tl.BUSY),
                ("FREE", tl.GONE, tl.FREE),
                ("FREE", tl.INCONCLUSIVE, tl.INCONCLUSIVE),
                ("ERROR", tl.BUSY, tl.BUSY),
                ("ERROR", tl.GONE, tl.INCONCLUSIVE),
                ("ERROR", tl.INCONCLUSIVE, tl.INCONCLUSIVE),
            ]
            for ofd, pgid, expected in table:
                tl.group_predicate = lambda *a, _p=pgid, **k: _p
                verdict = tl.record_run_live(
                    tl.WELLFORMED, rec, ofd_adopted=True,
                    descendants_probe=lambda _o=ofd: _o)
                self.assertEqual(
                    verdict, expected,
                    f"adopted (ofd={ofd}, pgid={pgid}) -> {verdict}, expected {expected}")
                # No combination other than (FREE, GONE) may be FREE.
                if (ofd, pgid) != ("FREE", tl.GONE):
                    self.assertNotEqual(
                        verdict, tl.FREE,
                        f"(ofd={ofd}, pgid={pgid}) must NOT be FREE")
        finally:
            tl.group_predicate = saved

    def test_MB_inconclusive_never_free(self):
        """Any INCONCLUSIVE signal (OFD ERROR or PGID INCONCLUSIVE) -> never FREE."""
        rec = valid_record()
        saved = tl.group_predicate
        try:
            for ofd in ("HELD", "FREE", "ERROR"):
                for pgid in (tl.BUSY, tl.GONE, tl.INCONCLUSIVE):
                    if ofd == "ERROR" or pgid == tl.INCONCLUSIVE:
                        tl.group_predicate = lambda *a, _p=pgid, **k: _p
                        verdict = tl.record_run_live(
                            tl.WELLFORMED, rec, ofd_adopted=True,
                            descendants_probe=lambda _o=ofd: _o)
                        self.assertNotEqual(
                            verdict, tl.FREE,
                            f"inconclusive input (ofd={ofd}, pgid={pgid}) was FREE")
        finally:
            tl.group_predicate = saved


class MBGapTests(Base):
    """M-B remaining coverage: UNKNOWN under adoption/non-adoption, LEGACY ignoring
    OFD adoption, the released-record shortcut under adoption, and end-to-end
    INCONCLUSIVE -> exit 76."""

    def test_MB_unknown_adopted(self):
        # UNKNOWN + adopted OFD: the OFD probe is the only signal.
        for ofd, expected in (("HELD", tl.BUSY), ("FREE", tl.FREE),
                              ("ERROR", tl.INCONCLUSIVE)):
            verdict = tl.record_run_live(
                tl.UNKNOWN, {}, ofd_adopted=True, descendants_probe=lambda _o=ofd: _o)
            self.assertEqual(verdict, expected, f"UNKNOWN adopted ofd={ofd}")

    def test_MB_unknown_non_adopted(self):
        # UNKNOWN + non-adopted: no trustworthy signal -> INCONCLUSIVE (fail closed),
        # even if an OFD probe would say FREE (it must be ignored when not adopted).
        verdict = tl.record_run_live(
            tl.UNKNOWN, {}, ofd_adopted=False, descendants_probe=lambda: "FREE")
        self.assertEqual(verdict, tl.INCONCLUSIVE)

    def test_MB_legacy_ignores_ofd_adoption(self):
        me = os.getpid()
        # LEGACY live child: BUSY via PID identity, even with adoption + probe FREE.
        live = valid_record(holder_pid=None, child_pid=me,
                            child_started=tl.process_start(me))
        del live["child_pgid"]
        self.assertEqual(
            tl.record_run_live(tl.LEGACY, live, ofd_adopted=True,
                               descendants_probe=lambda: "FREE"),
            tl.BUSY, "LEGACY must use PID identity and ignore OFD adoption")
        # LEGACY gone child: FREE via PID identity, even with adoption + probe HELD.
        gone = valid_record(holder_pid=None, child_pid=2_000_000_000,
                            child_started="Sun Nov  8 11:04:17 2026")
        del gone["child_pgid"]
        self.assertEqual(
            tl.record_run_live(tl.LEGACY, gone, ofd_adopted=True,
                               descendants_probe=lambda: "HELD"),
            tl.FREE, "LEGACY gone must be FREE regardless of OFD adoption")

    def test_MB_released_shortcut_under_adoption(self):
        # A released WELLFORMED record (all identity fields null) short-circuits to
        # FREE even under adoption, before the OFD/PGID branch is consulted.
        released = valid_record(holder_pid=None, child_pid=None, child_pgid=None)
        saved = tl.group_predicate
        try:
            tl.group_predicate = lambda *a, **k: tl.BUSY  # would force BUSY if consulted
            verdict = tl.record_run_live(
                tl.WELLFORMED, released, ofd_adopted=True,
                descendants_probe=lambda: "HELD")       # would force BUSY if consulted
            self.assertEqual(verdict, tl.FREE,
                             "released record must short-circuit to FREE under adoption")
        finally:
            tl.group_predicate = saved

    def test_MB_end_to_end_inconclusive_exit_76(self):
        # An UNKNOWN on-disk record with no OFD adoption (no marker in the isolated
        # dir) yields INCONCLUSIVE; run() must refuse with exit 76.
        self.write_lock_bytes(b"this is not valid json -- torn/unknown record\n")
        self.assertFalse(os.path.exists(tl.OFD_GATE_MARKER_PATH))  # not adopted
        rc = tl.run(Args([sys.executable, "-c", "pass"], wait=0.0))
        self.assertEqual(rc, tl.EX_REFUSE_INCONCLUSIVE)
        self.assertEqual(rc, 76)


if __name__ == "__main__":
    unittest.main(verbosity=2)
