# AUDIT-13: the location helper's request validation, socket writes, shutdown record
# removal and ownership-record reconciliation.
# Loads the real scripts/location_bridge.py and drives its real functions with fakes.
# Run: python3 Tests/python/test_location_bridge_validation.py
import asyncio
import contextlib
import importlib.util
import io
import json
import os
import shutil
import signal
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("location_bridge", ROOT / "scripts" / "location_bridge.py")
lb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lb)

UDID = "00008130-0011223344556677"
TEST_AUTH = f"audit13-{uuid.uuid4().hex}"
OK_SET = {"success": True, "actual_channel": "usbmux", "endpoint_class": "direct",
          "physical_transport": "USB"}


def set_request(**changes):
    request = {"cmd": "set_location", "udid": UDID, "request_id": "r1",
               "session_generation": 1, "lat": 10.0, "lng": 20.0, "connection_type": "USB"}
    request.update(changes)
    return request


class BooleansAreNotNumbers(unittest.TestCase):
    def test_a_well_formed_request_is_valid(self):
        self.assertEqual(lb.validate_request(set_request()), (True, ""))
        self.assertEqual(lb.validate_request(set_request(session_generation=0, lat=0, lng=-1.5))[0], True)

    def test_a_boolean_coordinate_is_rejected(self):
        for field in ("lat", "lng"):
            for value in (True, False):
                valid, _ = lb.validate_request(set_request(**{field: value}))
                self.assertFalse(valid, f"{field}={value}")
        self.assertIsNone(lb.validate_coordinate(True))
        self.assertIsNone(lb.validate_coordinate(False))

    def test_a_boolean_session_generation_is_rejected(self):
        for value in (True, False):
            for cmd in ("set_location", "ping"):
                request = set_request(cmd=cmd, session_generation=value)
                valid, _ = lb.validate_request(request)
                self.assertFalse(valid, f"{cmd} session_generation={value}")


class FakeReader:
    def __init__(self, lines):
        self.lines = list(lines)
        self.reads = 0

    async def readline(self):
        self.reads += 1
        return self.lines.pop(0) if self.lines else b""


class FakeTransport:
    def __init__(self):
        self.aborted = False

    def abort(self):
        self.aborted = True


class FakeWriter:
    def __init__(self, drain):
        self._drain = drain
        self.transport = FakeTransport()
        self.written = []
        self.closed = False

    def write(self, data):
        self.written.append(data)

    async def drain(self):
        await self._drain()

    def close(self):
        self.closed = True

    async def wait_closed(self):
        return None


def ping_line(request_id):
    return (json.dumps({"cmd": "ping", "request_id": request_id, "session_generation": 1,
                        "auth_token": TEST_AUTH}) + "\n").encode()


class SocketWritesAreBounded(unittest.TestCase):
    def setUp(self):
        self.saved = (lb.process_command, getattr(lb, "SOCKET_WRITE_TIMEOUT_SECONDS", None))

        async def process(connection, request):
            return {"success": True}

        lb.process_command = process
        lb.SOCKET_WRITE_TIMEOUT_SECONDS = 0.2

    def tearDown(self):
        lb.process_command = self.saved[0]
        if self.saved[1] is None:
            del lb.SOCKET_WRITE_TIMEOUT_SECONDS
        else:
            lb.SOCKET_WRITE_TIMEOUT_SECONDS = self.saved[1]

    def serve(self, writer):
        reader = FakeReader([ping_line("p1"), ping_line("p2")])
        clients = set()

        async def run():
            await asyncio.wait_for(lb._handle_socket_client(
                reader, writer, None, TEST_AUTH, "helper-t", "/nonexistent/helper.json", clients), 5.0)

        asyncio.run(run())
        return reader, clients

    def test_a_client_that_went_away_ends_its_handler_quietly(self):
        for error in (BrokenPipeError, ConnectionResetError):
            async def drain(error=error):
                raise error()
            writer = FakeWriter(drain)
            reader, clients = self.serve(writer)
            self.assertEqual(reader.reads, 1, f"{error.__name__}: the handler kept serving a closed client")
            self.assertTrue(writer.closed)
            self.assertEqual(clients, set())

    def test_a_client_that_stops_reading_ends_its_handler_within_the_timeout(self):
        async def drain():
            await asyncio.sleep(3600)
        writer = FakeWriter(drain)
        reader, clients = self.serve(writer)
        self.assertEqual(reader.reads, 1, "the handler kept serving a stalled client")
        self.assertTrue(writer.transport.aborted, "the stalled connection was not aborted")
        self.assertEqual(clients, set())

    def test_a_client_that_reads_is_served_as_before(self):
        async def drain():
            return None
        writer = FakeWriter(drain)
        reader, _ = self.serve(writer)
        self.assertEqual(len(writer.written), 2)
        self.assertEqual([json.loads(line)["request_id"] for line in writer.written], ["p1", "p2"])
        self.assertFalse(writer.transport.aborted)

    # PR 27 review (cubic 4986349020): BrokenPipeError and ConnectionResetError are two OSErrors; a
    # disconnected client can raise others (EPIPE variants, ENOTCONN, EHOSTUNREACH).
    def test_any_os_error_while_sending_ends_the_handler(self):
        async def drain():
            raise OSError(57, "Socket is not connected")
        writer = FakeWriter(drain)
        reader, clients = self.serve(writer)
        self.assertEqual(reader.reads, 1)
        self.assertTrue(writer.transport.aborted)
        self.assertTrue(writer.closed)
        self.assertEqual(clients, set())

    def test_an_os_error_while_closing_is_contained(self):
        async def drain():
            return None

        class ClosingFails(FakeWriter):
            async def wait_closed(self):
                raise OSError(57, "Socket is not connected")

        writer = ClosingFails(drain)
        reader, clients = self.serve(writer)
        self.assertEqual(len(writer.written), 2)
        self.assertTrue(writer.transport.aborted)
        self.assertEqual(clients, set())


class ShutdownRemovesOnlyThisHelpersRecord(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.mkdtemp(prefix="pc-a13-")
        self.record_path = os.path.join(self.directory, "helper.json")
        self.socket_path = os.path.join(self.directory, "h.sock")
        self.token_path = os.path.join(self.directory, "token")
        with open(self.token_path, "w", encoding="utf-8") as token_file:
            token_file.write(TEST_AUTH)
        os.chmod(self.token_path, 0o600)
        self.saved = (sys.argv, signal.getsignal(signal.SIGTERM), signal.getsignal(signal.SIGINT))

    def tearDown(self):
        sys.argv = self.saved[0]
        signal.signal(signal.SIGTERM, self.saved[1])
        signal.signal(signal.SIGINT, self.saved[2])
        # Only the directory mkdtemp created for this test.
        shutil.rmtree(self.directory)

    def run_main(self):
        sys.argv = ["location_bridge.py", "--socket", self.socket_path,
                    "--token-file", self.token_path, "--record-file", self.record_path]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            lb.main()
        return output.getvalue()

    def test_a_record_naming_another_helper_survives_even_with_this_pid(self):
        # A successor's record that carries a reused PID equal to ours.
        other_socket = os.path.join(self.directory, "other.sock")
        with lb._helper_record_lock(self.record_path):
            lb._replace_helper_record(self.record_path, lb._helper_identity_record(
                other_socket, "other-auth", "successor-helper"))
        record = lb._read_helper_record(self.record_path)
        self.assertEqual(record["pid"], os.getpid())
        # A non-socket file at socket_path makes _prepare_socket_path fail before this helper publishes.
        Path(self.socket_path).write_text("blocker", encoding="utf-8")
        output = self.run_main()
        self.assertIn("Internal error", output)
        self.assertTrue(os.path.exists(self.record_path), "a successor's record was removed by PID")
        self.assertEqual(lb._read_helper_record(self.record_path)["helper_id"], "successor-helper")

    def test_this_helpers_own_record_is_removed_after_a_failed_start(self):
        # The record is published before the bind; a path over the AF_UNIX limit fails the bind.
        long_directory = os.path.join(self.directory, "d" * 120)
        os.mkdir(long_directory, 0o700)
        self.socket_path = os.path.join(long_directory, "h.sock")
        output = self.run_main()
        self.assertIn("Internal error", output)
        self.assertFalse(os.path.exists(self.record_path), "this helper's own record was left behind")

    # PR 27 review (sourcery 4986349004): a token that fails to load leaves no helper_id, and this
    # helper never published a record, so a record carrying our (reused) PID is another helper's.
    def test_a_record_with_this_pid_survives_a_token_that_fails_to_load(self):
        other_socket = os.path.join(self.directory, "other.sock")
        with lb._helper_record_lock(self.record_path):
            lb._replace_helper_record(self.record_path, lb._helper_identity_record(
                other_socket, "other-auth", "successor-helper"))
        self.assertEqual(lb._read_helper_record(self.record_path)["pid"], os.getpid())
        os.chmod(self.token_path, 0o644)  # _load_auth_token refuses a token others can read
        output = self.run_main()
        self.assertIn("Internal error", output)
        self.assertTrue(os.path.exists(self.record_path), "another helper's record was removed by PID")
        self.assertEqual(lb._read_helper_record(self.record_path)["helper_id"], "successor-helper")


def status_request(request_id, udid=UDID):
    return {"cmd": "connection_status", "udid": udid, "request_id": request_id, "session_generation": 1}


class AFailedOwnershipRecordIsReconciled(unittest.TestCase):
    # The retry runs only for the command's own device: commands for other devices run
    # concurrently, and a retry outside the device's command lock could write an older
    # result over a newer one.
    def setUp(self):
        self._directory = tempfile.TemporaryDirectory()
        self.path = os.path.join(self._directory.name, "helper.json")
        self.sock_path = os.path.join(self._directory.name, "sock")
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-id")
        self.saved = (lb.process_command, lb.json.dump)
        lb._unrecorded_location_results.clear()

        async def process(connection, request):
            if request["cmd"] == "set_location":
                return dict(OK_SET)
            return {"success": True}

        lb.process_command = process

    def tearDown(self):
        lb.process_command, lb.json.dump = self.saved
        lb._unrecorded_location_results.clear()
        self._directory.cleanup()

    def execute(self, request):
        return asyncio.run(lb._execute_validated_socket_command(None, request, self.path))

    def break_writes(self):
        def broken_dump(obj, destination, **kwargs):
            raise OSError("disk full")
        lb.json.dump = broken_dump

    def sessions(self):
        return lb._read_helper_record(self.path).get("active_sessions", [])

    def test_a_later_command_writes_the_unrecorded_session(self):
        self.break_writes()
        response = self.execute(set_request())
        self.assertEqual(response["code"], "OWNERSHIP_RECORD_FAILED")
        self.assertTrue(response["location_may_be_active"])
        self.assertEqual(self.sessions(), [])
        lb.json.dump = self.saved[1]
        self.assertTrue(self.execute(status_request("p"))["success"])
        sessions = self.sessions()
        self.assertEqual(len(sessions), 1)
        self.assertEqual(sessions[0]["request_id"], "r1")
        self.assertEqual(sessions[0]["device_id_sha256"], lb._device_id_digest({"udid": UDID}))
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_a_newer_result_for_the_device_replaces_the_unrecorded_one(self):
        self.break_writes()
        self.execute(set_request(request_id="r1", lat=1.0))
        self.execute(set_request(request_id="r2", lat=2.0))
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        sessions = self.sessions()
        self.assertEqual([s["request_id"] for s in sessions], ["r2"])

    def test_an_unrecorded_clear_removes_the_session_once_writes_work(self):
        self.execute(set_request(request_id="r1"))
        self.assertEqual(len(self.sessions()), 1)
        self.break_writes()
        response = self.execute(set_request(cmd="clear_location", request_id="c1"))
        self.assertEqual(response["code"], "OWNERSHIP_RECORD_FAILED")
        self.assertFalse(response["location_may_be_active"])
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        self.assertEqual(self.sessions(), [])

    def test_a_write_that_still_fails_keeps_the_result_for_the_next_command(self):
        self.break_writes()
        self.execute(set_request())
        self.execute(status_request("p"))
        self.assertEqual(len(lb._unrecorded_location_results), 1)
        lb.json.dump = self.saved[1]
        self.execute(status_request("p2"))
        self.assertEqual(len(self.sessions()), 1)

    def test_another_devices_command_leaves_the_result_pending(self):
        self.break_writes()
        self.execute(set_request())
        lb.json.dump = self.saved[1]
        self.execute(status_request("other", udid="00008130-1111111111111111"))
        self.assertEqual(self.sessions(), [])
        self.assertEqual(len(lb._unrecorded_location_results), 1)
        self.execute(status_request("p"))
        self.assertEqual(len(self.sessions()), 1)

    # PR 27 review round 1: a replayed result keeps its own times (sourcery 4986349009), only a
    # successful mutation replaces a pending success (sourcery 4986349003), and a pending set whose
    # connection closed is history, not a held location (sourcery 4986348999, coderabbit 4986353513).
    def results(self):
        return lb._read_helper_record(self.path).get("recent_results", [])

    def test_a_replayed_result_keeps_the_time_it_was_applied(self):
        with mock.patch.object(lb.time, "time", return_value=1000.0):
            self.break_writes()
            self.execute(set_request(request_id="r1"))
        lb.json.dump = self.saved[1]
        with mock.patch.object(lb.time, "time", return_value=5000.0):
            self.execute(status_request("p"))
        self.assertEqual([s["acknowledged_at"] for s in self.sessions()], [1000.0])
        self.assertEqual([r["completed_at"] for r in self.results() if r["request_id"] == "r1"], [1000.0])

    def failing_device(self):
        async def process(connection, request):
            return {"success": False, "error": "device refused", "code": "DEVICE_ERROR"}
        lb.process_command = process

    def test_a_later_failed_set_keeps_the_pending_success_when_its_own_write_fails(self):
        self.break_writes()
        self.execute(set_request(request_id="r1"))
        self.failing_device()
        response = self.execute(set_request(request_id="r2", lat=2.0))
        self.assertFalse(response["success"])
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r1"], "a failed set erased the pending success")

    def test_a_later_failed_set_keeps_the_pending_success_when_its_own_write_works(self):
        lb.json.dump = FailingDump(self.saved[1], 1)
        self.execute(set_request(request_id="r1"))       # its write fails: pending
        lb.json.dump = FailingDump(self.saved[1], 1)
        self.failing_device()
        self.execute(set_request(request_id="r2", lat=2.0))  # the retry fails, its own write works
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r1"], "a recorded failure dropped the pending success")
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_a_later_successful_clear_still_replaces_the_pending_set(self):
        self.break_writes()
        self.execute(set_request(request_id="r1"))
        self.execute(set_request(cmd="clear_location", request_id="c1"))
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        self.assertEqual(self.sessions(), [])

    def test_a_pending_set_whose_connection_closed_is_not_restored(self):
        self.break_writes()
        self.execute(set_request(request_id="r1"))
        lb._device_connection_closed(self.path, UDID)    # its forget write fails too
        lb.json.dump = self.saved[1]
        self.execute(status_request("p"))
        self.assertEqual(self.sessions(), [], "a closed connection's location came back as active")
        self.assertEqual([r["request_id"] for r in self.results() if r["success"]], ["r1"], "the applied result was lost")
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_a_closed_connection_forgets_the_recorded_session(self):
        self.execute(set_request(request_id="r1"))
        self.assertEqual(len(self.sessions()), 1)
        lb._device_connection_closed(self.path, UDID)
        self.assertEqual(self.sessions(), [])

    def test_another_devices_closed_connection_keeps_the_pending_set(self):
        self.break_writes()
        self.execute(set_request(request_id="r1"))
        lb.json.dump = self.saved[1]
        lb._device_connection_closed(self.path, "00008130-1111111111111111")
        self.execute(status_request("p"))
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r1"])


class FailingDump:
    """json.dump that fails its first `failures` calls, then writes."""
    def __init__(self, real, failures):
        self.real, self.failures = real, failures

    def __call__(self, obj, destination, **kwargs):
        if self.failures > 0:
            self.failures -= 1
            raise OSError("disk full")
        return self.real(obj, destination, **kwargs)


class ABooleanGenerationIsNeverEchoed(unittest.TestCase):
    # PR 27 review (sourcery 4986349006, cubic 4986349023): `bool` is an `int` in Python, so a
    # rejected `session_generation: true` was echoed into a field Swift decodes as UInt64, and the
    # client failed to decode the rejection itself.
    def setUp(self):
        self.saved = lb._stdin_reader

    def tearDown(self):
        lb._stdin_reader = self.saved

    def test_the_socket_rejection_carries_no_boolean_generation(self):
        async def drain():
            return None
        for value in (True, False):
            line = (json.dumps({"cmd": "ping", "request_id": "b1", "session_generation": value,
                                "auth_token": TEST_AUTH}) + "\n").encode()
            writer = FakeWriter(drain)
            asyncio.run(asyncio.wait_for(lb._handle_socket_client(
                FakeReader([line]), writer, None, TEST_AUTH, "helper-t", "/nonexistent/helper.json", set()), 5.0))
            response = json.loads(writer.written[0])
            self.assertEqual(response["code"], "INVALID_REQUEST")
            self.assertEqual(response["request_id"], "b1")
            self.assertNotIn("session_generation", response, f"session_generation={value} was echoed")

    def test_the_stdio_rejection_carries_no_boolean_generation(self):
        async def lines():
            yield json.dumps({"cmd": "ping", "request_id": "b2", "session_generation": True})
        lb._stdin_reader = lines
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            asyncio.run(lb._process_commands(None))
        response = json.loads(output.getvalue().splitlines()[0])
        self.assertEqual(response["code"], "INVALID_REQUEST")
        self.assertNotIn("session_generation", response)


class DeferredResultsAreBoundToTheirHelper(unittest.TestCase):
    # PR 27 review round 2 (coderabbit 4987221286): a delayed result from an earlier helper must
    # never modify a successor helper's ownership record; stale entries are discarded while
    # matching-helper retries stay preserved.
    def setUp(self):
        self._directory = tempfile.TemporaryDirectory()
        self.path = os.path.join(self._directory.name, "helper.json")
        self.sock_path = os.path.join(self._directory.name, "sock")
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-a")
        self.saved = (lb.process_command, lb.json.dump)
        lb._unrecorded_location_results.clear()

        async def process(connection, request):
            if request["cmd"] == "set_location":
                return dict(OK_SET)
            return {"success": True}

        lb.process_command = process
        self.connection = lb.DeviceConnection()

    def tearDown(self):
        lb.process_command, lb.json.dump = self.saved
        lb._unrecorded_location_results.clear()
        self._directory.cleanup()

    def send_over_socket(self, helper_id, request):
        payload = dict(request)
        payload["auth_token"] = TEST_AUTH
        line = (json.dumps(payload) + "\n").encode()

        async def drain():
            return None

        writer = FakeWriter(drain)
        asyncio.run(asyncio.wait_for(lb._handle_socket_client(
            FakeReader([line]), writer, self.connection, TEST_AUTH, helper_id, self.path, set()
        ), 5.0))
        return json.loads(writer.written[0])

    def break_writes(self):
        def broken_dump(obj, destination, **kwargs):
            raise OSError("disk full")
        lb.json.dump = broken_dump

    def sessions(self):
        return lb._read_helper_record(self.path).get("active_sessions", [])

    def results(self):
        return lb._read_helper_record(self.path).get("recent_results", [])

    def test_a_stale_helpers_deferred_clear_does_not_erase_a_successors_session(self):
        self.assertTrue(self.send_over_socket("helper-a", set_request(request_id="r-a"))["success"])
        self.break_writes()
        clear_resp = self.send_over_socket("helper-a", set_request(cmd="clear_location", request_id="c-a"))
        self.assertEqual(clear_resp["code"], "OWNERSHIP_RECORD_FAILED")

        # Successor helper B (a separate process) publishes at the same record path and records
        # its own active session without seeing helper A's in-memory pending dictionary.
        lb.json.dump = self.saved[1]
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-b")
        lb._record_location_result(self.path, set_request(request_id="r-b"), dict(OK_SET))
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r-b"])

        # An already-connected client sends helper A a connection_status request.
        self.assertTrue(self.send_over_socket("helper-a", status_request("p-a"))["success"])

        self.assertEqual(lb._read_helper_record(self.path)["helper_id"], "helper-b")
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r-b"],
                         "helper A's stale clear erased helper B's active session")
        self.assertNotIn("c-a", [r["request_id"] for r in self.results()],
                         "helper A's stale clear polluted helper B's recent_results")
        self.assertEqual(lb._unrecorded_location_results, {},
                         "stale pending result was not discarded after seeing successor helper B")

    def test_a_stale_helpers_deferred_set_does_not_pollute_a_successors_record(self):
        self.break_writes()
        resp = self.send_over_socket("helper-a", set_request(request_id="r-a"))
        self.assertEqual(resp["code"], "OWNERSHIP_RECORD_FAILED")

        lb.json.dump = self.saved[1]
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-b")
        self.assertTrue(self.send_over_socket("helper-a", status_request("p-a"))["success"])

        self.assertEqual(self.sessions(), [], "helper A's stale set added a session to helper B's record")
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_a_matching_helper_still_retries_and_preserves_pending_on_write_error(self):
        # Uppercase helper_id in record (Foundation JSONEncoder casing) still matches.
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "HELPER-A")
        self.assertTrue(self.send_over_socket("helper-a", set_request(request_id="r-a"))["success"])
        self.break_writes()
        self.send_over_socket("helper-a", set_request(cmd="clear_location", request_id="c-a"))
        # First retry still fails to write: pending entry must stay queued.
        self.send_over_socket("helper-a", status_request("p1"))
        self.assertEqual(len(lb._unrecorded_location_results), 1)
        # Once writes succeed, the matching helper clears its own session.
        lb.json.dump = self.saved[1]
        self.send_over_socket("helper-a", status_request("p2"))
        self.assertEqual(self.sessions(), [])
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_a_stale_helpers_connection_close_does_not_erase_a_successors_session(self):
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-b")
        lb._record_location_result(self.path, set_request(request_id="r-b"), dict(OK_SET))
        lb._device_connection_closed(self.path, UDID, helper_id="helper-a")
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r-b"],
                         "helper A's disconnect erased helper B's active session")

    def test_a_stale_helpers_fresh_mutation_does_not_modify_a_successors_record(self):
        lb._write_helper_record(self.path, self.sock_path, TEST_AUTH, "helper-b")
        lb._record_location_result(self.path, set_request(request_id="r-b"), dict(OK_SET))
        resp = self.send_over_socket("helper-a", set_request(cmd="clear_location", request_id="c-a"))
        self.assertEqual(resp["code"], "OWNERSHIP_RECORD_FAILED")
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r-b"])
        self.assertEqual(lb._unrecorded_location_results, {})

    def test_ddi_mount_does_not_replay_unrecorded_results_outside_command_lock(self):
        self.break_writes()
        resp = self.send_over_socket("helper-a", set_request(request_id="r-a"))
        self.assertEqual(resp["code"], "OWNERSHIP_RECORD_FAILED")
        self.assertEqual(len(lb._unrecorded_location_results), 1)
        lb.json.dump = self.saved[1]
        mount_req = {"cmd": "ddi_mount", "udid": UDID, "request_id": "m1", "session_generation": 1}
        self.assertTrue(self.send_over_socket("helper-a", mount_req)["success"])
        self.assertEqual(self.sessions(), [], "ddi_mount wrote helper.json outside command_lock")
        self.assertEqual(len(lb._unrecorded_location_results), 1,
                         "ddi_mount drained pending results outside command_lock")
        # A subsequent locked command still reconciles the pending result cleanly.
        self.assertTrue(self.send_over_socket("helper-a", status_request("p1"))["success"])
        self.assertEqual([s["request_id"] for s in self.sessions()], ["r-a"])
        self.assertEqual(lb._unrecorded_location_results, {})


if __name__ == "__main__":
    unittest.main()
