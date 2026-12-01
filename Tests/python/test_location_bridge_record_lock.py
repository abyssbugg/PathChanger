"""helper.json updates are serialized across devices, threads and processes (P2-1, R-12).

Loads the real scripts/location_bridge.py and drives its real record functions.
Run: python3 Tests/python/test_location_bridge_record_lock.py
"""
import fcntl
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("location_bridge", ROOT / "scripts" / "location_bridge.py")
lb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lb)


def request(udid, request_id, lat):
    return {"cmd": "set_location", "udid": udid, "request_id": request_id,
            "session_generation": 1, "lat": lat, "lng": 1.0, "connection_type": "USB"}


RESPONSE = {"success": True, "actual_channel": "usbmux", "endpoint_class": "direct",
            "physical_transport": "USB"}


def digest(udid):
    return lb._device_id_digest({"udid": udid})


class RecordLockTests(unittest.TestCase):
    def setUp(self):
        self._directory = tempfile.TemporaryDirectory()
        self.path = os.path.join(self._directory.name, "helper.json")
        lb._write_helper_record(self.path, "/tmp/sock", "token", "helper-id")
        self._read, self._replace, self._dump = lb._read_helper_record, lb._replace_helper_record, lb.json.dump

    def tearDown(self):
        lb._read_helper_record, lb._replace_helper_record, lb.json.dump = self._read, self._replace, self._dump
        self._directory.cleanup()

    def test_two_devices_updating_at_once_keep_both_updates(self):
        a_read, b_read = threading.Event(), threading.Event()
        real_read, real_replace = self._read, self._replace

        def read(path):
            record = real_read(path)
            (b_read if threading.current_thread().name == "B" else a_read).set()
            return record

        def replace(path, record):
            if threading.current_thread().name == "A":
                # Hold A's write window open until B has read (or 1 s passes, as
                # it must when a lock keeps B out until A has written).
                b_read.wait(1.0)
            real_replace(path, record)

        lb._read_helper_record, lb._replace_helper_record = read, replace
        errors = []

        def run(udid, request_id, lat):
            try:
                lb._record_location_result(self.path, request(udid, request_id, lat), RESPONSE)
            except Exception as error:  # surfaced below as an assertion
                errors.append(error)

        a = threading.Thread(target=run, args=("UDID-A", "ra", 10.0), name="A")
        a.start()
        self.assertTrue(a_read.wait(2.0), "A never read the record")
        b = threading.Thread(target=run, args=("UDID-B", "rb", 20.0), name="B")
        b.start()
        a.join(5.0)
        b.join(5.0)
        self.assertEqual(errors, [])
        record = real_read(self.path)
        sessions = {s["device_id_sha256"] for s in record["active_sessions"]}
        results = {r["request_id"] for r in record["recent_results"]}
        self.assertEqual(sessions, {digest("UDID-A"), digest("UDID-B")}, "an active session was lost")
        self.assertEqual(results, {"ra", "rb"}, "a recent result was lost")
        self.assertEqual(record["helper_id"], "helper-id")

    def test_the_lock_is_a_file_lock_that_another_process_respects(self):
        self.assertTrue(hasattr(lb, "_helper_record_lock"), "no helper record lock")
        # The child wraps its own flock: a refused non-blocking attempt prints
        # "blocked" before it waits. While this process holds the lock, the
        # child's first line must be "blocked", never "done". No timing guess.
        child_source = (
            "import fcntl, importlib.util, sys\n"
            f"s = importlib.util.spec_from_file_location('lb', {str(ROOT / 'scripts' / 'location_bridge.py')!r})\n"
            "lb = importlib.util.module_from_spec(s); s.loader.exec_module(lb)\n"
            "real = fcntl.flock\n"
            "def flock(fd, op):\n"
            "    if op == fcntl.LOCK_EX:\n"
            "        try:\n"
            "            real(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
            "            print('acquired', flush=True)\n"
            "            return\n"
            "        except BlockingIOError:\n"
            "            print('blocked', flush=True)\n"
            "    real(fd, op)\n"
            "lb.fcntl.flock = flock\n"
            "request = {'cmd': 'set_location', 'udid': 'UDID-B', 'request_id': 'rb', 'session_generation': 1,\n"
            "           'lat': 20.0, 'lng': 1.0, 'connection_type': 'USB'}\n"
            "response = {'success': True, 'actual_channel': 'usbmux', 'endpoint_class': 'direct', 'physical_transport': 'USB'}\n"
            f"lb._record_location_result({self.path!r}, request, response)\n"
            "print('done', flush=True)\n"
        )
        with lb._helper_record_lock(self.path):
            child = subprocess.Popen([sys.executable, "-B", "-c", child_source],
                                     stdout=subprocess.PIPE, text=True)
            try:
                first = child.stdout.readline().strip()
            except BaseException:
                child.kill()
                raise
        try:
            rest = child.stdout.read().split()
            child.wait(30.0)
        finally:
            child.stdout.close()
        self.assertEqual(first, "blocked", "the other process updated the record while this one held the lock")
        self.assertEqual(rest, ["done"])
        self.assertEqual(child.returncode, 0)
        record = self._read(self.path)
        self.assertEqual([r["request_id"] for r in record["recent_results"]], ["rb"])

    def _lock_is_held(self):
        probe = os.open(self.path + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        else:
            fcntl.flock(probe, fcntl.LOCK_UN)
            return False
        finally:
            os.close(probe)

    def test_every_writer_takes_the_lock(self):
        self.assertTrue(hasattr(lb, "_helper_record_lock"), "no helper record lock")
        self.assertTrue(hasattr(lb, "_remove_owned_record"), "no shutdown record removal")
        replaced, read = [], []
        real_replace, real_read = self._replace, self._read

        def replace(path, record):
            replaced.append(self._lock_is_held())
            real_replace(path, record)

        def read_record(path):
            read.append(self._lock_is_held())
            return real_read(path)

        lb._replace_helper_record, lb._read_helper_record = replace, read_record
        lb._write_helper_record(self.path, "/tmp/sock", "token", "helper-id")
        lb._record_location_result(self.path, request("UDID-A", "ra", 10.0), RESPONSE)
        lb._forget_device_sessions(self.path, "UDID-A")
        lb._remove_owned_record(self.path)
        # identity publish, result, forget: three replaces; result, forget, removal: three reads.
        self.assertEqual(replaced, [True, True, True], "a record write ran without the lock")
        self.assertEqual(read, [True, True, True], "a read-then-write ran without the lock")
        self.assertFalse(os.path.exists(self.path), "this helper's record was not removed")

    def test_shutdown_never_removes_another_helpers_record(self):
        self.assertTrue(hasattr(lb, "_remove_owned_record"), "no shutdown record removal")
        record = self._read(self.path)
        record["pid"] = os.getpid() + 100000
        with lb._helper_record_lock(self.path):
            self._replace(self.path, record)
        lb._remove_owned_record(self.path)
        self.assertTrue(os.path.exists(self.path), "a successor's record was removed")

    def test_a_failed_write_leaves_the_previous_record_intact(self):
        before = Path(self.path).read_bytes()

        def broken_dump(obj, destination, **kwargs):
            destination.write('{"partial')
            raise OSError("disk full")

        lb.json.dump = broken_dump
        with self.assertRaises(OSError):
            lb._record_location_result(self.path, request("UDID-A", "ra", 10.0), RESPONSE)
        lb.json.dump = self._dump
        self.assertEqual(Path(self.path).read_bytes(), before, "the record was written in place")
        json.loads(before)
        leftovers = [n for n in os.listdir(self._directory.name) if n.endswith(".tmp")]
        self.assertEqual(leftovers, [])

    def test_the_lock_file_is_owner_only_and_never_follows_a_symlink(self):
        self.assertTrue(hasattr(lb, "_helper_record_lock"), "no helper record lock")
        with lb._helper_record_lock(self.path):
            pass
        mode = os.stat(self.path + ".lock").st_mode & 0o777
        self.assertEqual(mode, 0o600)
        os.unlink(self.path + ".lock")
        target = os.path.join(self._directory.name, "target")
        Path(target).write_text("keep")
        # Owner-only, so only O_NOFOLLOW (not the mode check) can refuse it.
        os.chmod(target, 0o600)
        os.symlink(target, self.path + ".lock")
        with self.assertRaises(OSError):
            with lb._helper_record_lock(self.path):
                pass
        self.assertEqual(Path(target).read_text(), "keep")


if __name__ == "__main__":
    unittest.main()
