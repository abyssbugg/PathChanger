"""AUDIT-01: a long Developer Disk Image mount never starves liveness probes.

Serves the real scripts/location_bridge.py socket handler over a real Unix socket,
with a real DeviceConnection whose image mount is held open by the test. Before the
fix every socket command with a UDID took the device's command lock, so three
connection_status probes queued behind the mount and the app's health monitor
declared a healthy tunnel dead. Run: python3 Tests/python/test_location_bridge_ddi_lock.py
"""
import asyncio
import importlib.util
import json
import os
import secrets
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("location_bridge", ROOT / "scripts" / "location_bridge.py")
lb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lb)

UDID = "00008120-000A1B2C3D4E5F60"
TOKEN = secrets.token_hex(16)  # a fresh fixture token per run
PROMPT = 1.0  # a probe answered within this many seconds was not queued behind the mount


class Location:
    def __init__(self, log):
        self.log = log

    async def set(self, lat, lng):
        self.log.append("set")

    async def clear(self):
        self.log.append("clear")


class Stack:
    async def aclose(self):
        return None


class HeldDevice:
    """A real DeviceConnection holding a fake connection; its image mount and,
    when asked, its location set wait for the test to release them."""

    def __init__(self):
        self.log = []
        self.mount_started = asyncio.Event()
        self.release_mount = asyncio.Event()
        self.held = [self.release_mount]  # released when a scenario ends, pass or fail
        self.mounts = 0
        conn = lb.DeviceConnection()
        conn._initialized = True
        conn._image_mounter_service = object()
        conn._ddi_auto_mount = object()
        conn._service_cache[conn._cache_key(UDID, None)] = {
            "stack": Stack(), "provider": "provider", "dvt": object(),
            "location": Location(self.log), "channel": "userspaceRSD",
            "endpoint_class": "remoteServiceDiscovery", "physical_transport": "USB",
        }

        async def prove(cache_key, cached=None):
            return None

        async def mount(key, provider):
            self.mounts += 1
            self.mount_started.set()
            await self.release_mount.wait()

        conn._prove_dvt = prove
        conn._mount_ddi = mount
        self.conn = conn


SOCKET_PATH_LIMIT = 104  # AF_UNIX paths are limited to ~104 bytes


def socket_directory(prefix):
    # A private directory (mkdtemp: mode 0700, a unique name) for the test socket: in
    # the user's temp directory when the socket path fits there, else in /tmp (PR 13
    # review: a long TMPDIR must not stop the tests from running).
    base = tempfile.gettempdir()
    probe = os.path.join(base, prefix + "x" * 8, "h.sock")  # mkdtemp adds 8 characters
    if len(os.fsencode(probe)) >= SOCKET_PATH_LIMIT:
        # mkdtemp makes a unique 0700 directory, so a shared /tmp is safe here; only
        # its short name is wanted.
        base = "/tmp"  # nosec B108
    return tempfile.mkdtemp(prefix=prefix, dir=base)


class SocketDirectoryFitsTheSocketPath(unittest.TestCase):
    def test_a_long_temp_directory_falls_back_to_a_short_private_one(self):
        long_tmp = "/" + "t" * 120
        with mock.patch.object(tempfile, "tempdir", long_tmp):
            directory = socket_directory("pc-a01-")
        try:
            self.assertFalse(directory.startswith(long_tmp), directory)
            self.assertLess(len(os.fsencode(os.path.join(directory, "h.sock"))), SOCKET_PATH_LIMIT)
            self.assertEqual(os.stat(directory).st_mode & 0o777, 0o700)
        finally:
            shutil.rmtree(directory)

    def test_a_short_temp_directory_is_used_as_it_is(self):
        directory = socket_directory("pc-a01-")
        try:
            fits = os.path.join(tempfile.gettempdir(), "pc-a01-xxxxxxxx", "h.sock")
            if len(os.fsencode(fits)) < SOCKET_PATH_LIMIT:
                self.assertTrue(directory.startswith(tempfile.gettempdir()), directory)
        finally:
            shutil.rmtree(directory)


class MountRecordReleasesTheConnection(unittest.TestCase):
    # PR 13 review: the mount record never keeps a closed connection alive.

    def mounted(self):
        device = HeldDevice()
        device.release_mount.set()
        key = device.conn._cache_key(UDID, None)
        reply = asyncio.run(device.conn.ddi_mount(UDID))
        self.assertTrue(reply.get("mounted"), reply)
        self.assertIn(key, device.conn._ddi_mount_successes)
        return device, key

    def test_closing_the_connection_forgets_its_mount(self):
        device, key = self.mounted()
        self.assertTrue(asyncio.run(device.conn._invalidate(key)))
        self.assertNotIn(key, device.conn._ddi_mount_successes)

    def test_closing_every_connection_forgets_every_mount(self):
        device, key = self.mounted()
        asyncio.run(device.conn.close_all())
        self.assertEqual(device.conn._ddi_mount_successes, {})

    def test_a_late_failure_on_an_old_connection_keeps_the_new_ones_mount(self):
        device, key = self.mounted()
        self.assertTrue(asyncio.run(device.conn._invalidate(key, expected={"an": "older connection"})))
        self.assertIn(key, device.conn._ddi_mount_successes)

    # PR 13 review round 3 (CodeRabbit 4976798744): the connection closes while the mount
    # runs; the mount finishing afterwards must not write the closed provider back.
    def mount_closing_during_the_mount(self, close):
        device = HeldDevice()
        device.release_mount.set()
        held_mount = device.conn._mount_ddi
        key = device.conn._cache_key(UDID, None)

        async def mount_then_close(cache_key, provider):
            await held_mount(cache_key, provider)
            await close(device.conn, key)

        device.conn._mount_ddi = mount_then_close
        # PR 13 review round 4 (cubic 4982162793): the mount itself still succeeds, so a
        # failure reply cannot make the "records nothing" checks pass.
        reply = asyncio.run(device.conn.ddi_mount(UDID))
        self.assertTrue(reply.get("success"), reply)
        self.assertTrue(reply.get("mounted"), reply)
        return device, key

    def test_a_mount_finishing_after_its_connection_closed_records_nothing(self):
        async def close(conn, key):
            self.assertTrue(await conn._invalidate(key))
        device, key = self.mount_closing_during_the_mount(close)
        self.assertNotIn(key, device.conn._ddi_mount_successes)

    def test_a_mount_finishing_after_every_connection_closed_records_nothing(self):
        async def close(conn, key):
            await conn.close_all()
        device, key = self.mount_closing_during_the_mount(close)
        self.assertEqual(device.conn._ddi_mount_successes, {})


class DDIMountDoesNotStarveProbes(unittest.TestCase):
    def setUp(self):
        self.directory = socket_directory("pc-a01-")
        self.socket_path = os.path.join(self.directory, "h.sock")
        self.assertLess(len(os.fsencode(self.socket_path)), SOCKET_PATH_LIMIT, self.socket_path)
        self.record_path = os.path.join(self.directory, "helper.json")
        self.streams = []

    def tearDown(self):
        # Only the directory mkdtemp created for this test.
        shutil.rmtree(self.directory)

    def serve(self, device, scenario):
        async def main():
            clients = set()
            server = await asyncio.start_unix_server(
                lambda reader, writer: lb._handle_socket_client(
                    reader, writer, device.conn, TOKEN, "helper-t", self.record_path, clients),
                path=self.socket_path)
            try:
                return await asyncio.wait_for(scenario(), 30.0)
            finally:
                # A failed check must not leave a handler waiting forever.
                for event in device.held:
                    event.set()
                for _, writer in self.streams:
                    writer.close()
                server.close()
                await asyncio.wait_for(server.wait_closed(), 5.0)
        return asyncio.run(main())

    async def client(self):
        stream = await asyncio.open_unix_connection(self.socket_path)
        self.streams.append(stream)
        return stream

    async def send(self, stream, cmd, **fields):
        reader, writer = stream
        request = {"cmd": cmd, "request_id": f"{cmd}-{id(fields)}", "session_generation": 1,
                   "auth_token": TOKEN, "udid": UDID, **fields}
        writer.write((json.dumps(request) + "\n").encode())
        await writer.drain()
        return json.loads((await reader.readline()).decode())

    def test_status_probes_answer_while_a_mount_is_held(self):
        device = HeldDevice()

        async def scenario():
            mount = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            await asyncio.wait_for(device.mount_started.wait(), 5.0)
            prober = await self.client()
            for attempt in range(3):
                try:
                    reply = await asyncio.wait_for(self.send(prober, "connection_status"), PROMPT)
                except TimeoutError:
                    return self.fail(f"probe {attempt + 1} queued behind the held mount")
                self.assertTrue(reply.get("connected"), reply)
            self.assertFalse(mount.done(), "the mount is still running")
            device.release_mount.set()
            reply = await mount
            self.assertTrue(reply.get("mounted"), reply)

        self.serve(device, scenario)

    def test_a_second_mount_waits_for_the_first_and_reuses_its_result(self):
        device = HeldDevice()

        async def scenario():
            first = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            await asyncio.wait_for(device.mount_started.wait(), 5.0)
            second = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            for _ in range(50):
                await asyncio.sleep(0.01)
            self.assertFalse(second.done(), "the second mount waits for the first")
            device.release_mount.set()
            replies = await asyncio.gather(first, second)
            for reply in replies:
                self.assertTrue(reply.get("mounted"), reply)
            self.assertEqual(device.mounts, 1, "the second mount coalesced into the first")

        self.serve(device, scenario)

    def test_a_queued_mount_never_reuses_a_mount_over_a_replaced_connection(self):
        # PR 13 review: the phone rebooted and reconnected while the first mount ran.
        # That mount's success belongs to the old connection; the queued mount mounts again.
        device = HeldDevice()
        held_mount = device.conn._mount_ddi
        key = device.conn._cache_key(UDID, None)

        async def mount_then_replace(cache_key, provider):
            await held_mount(cache_key, provider)
            if device.mounts == 1:
                device.conn._service_cache[key]["provider"] = object()

        device.conn._mount_ddi = mount_then_replace

        async def scenario():
            first = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            await asyncio.wait_for(device.mount_started.wait(), 5.0)
            second = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            for _ in range(50):
                await asyncio.sleep(0.01)
            device.release_mount.set()
            replies = await asyncio.gather(first, second)
            for reply in replies:
                self.assertTrue(reply.get("mounted"), reply)
            self.assertEqual(device.mounts, 2, "the queued mount mounted over the new connection")

        self.serve(device, scenario)

    def test_a_queued_mount_reports_a_connection_that_closed(self):
        # PR 13 review: the connection closed while the first mount ran (a disconnect).
        device = HeldDevice()
        held_mount = device.conn._mount_ddi
        key = device.conn._cache_key(UDID, None)

        async def mount_then_close(cache_key, provider):
            await held_mount(cache_key, provider)
            device.conn._service_cache.pop(key, None)

        device.conn._mount_ddi = mount_then_close

        async def scenario():
            first = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            await asyncio.wait_for(device.mount_started.wait(), 5.0)
            second = asyncio.ensure_future(self.send(await self.client(), "ddi_mount"))
            for _ in range(50):
                await asyncio.sleep(0.01)
            device.release_mount.set()
            await first
            reply = await second
            self.assertFalse(reply.get("success"), reply)
            self.assertEqual(reply.get("error"), "not connected", reply)

        self.serve(device, scenario)

    def test_a_probe_still_waits_behind_a_location_command(self):
        # The DVT connection carries one command at a time: set_location and
        # connection_status both use it, so they stay serialized per device.
        device = HeldDevice()
        set_started, release_set = asyncio.Event(), asyncio.Event()
        device.held.append(release_set)
        real_set = device.conn.set_location

        async def held_set(*args, **kwargs):
            set_started.set()
            await release_set.wait()
            return await real_set(*args, **kwargs)

        device.conn.set_location = held_set

        async def scenario():
            moving = asyncio.ensure_future(
                self.send(await self.client(), "set_location", lat=1.0, lng=2.0))
            await asyncio.wait_for(set_started.wait(), 5.0)
            probe = asyncio.ensure_future(self.send(await self.client(), "connection_status"))
            for _ in range(30):
                await asyncio.sleep(0.01)
            self.assertFalse(probe.done(), "the probe waits for the location command")
            release_set.set()
            await moving  # its record write is outside this test; only the order matters
            self.assertTrue((await probe).get("connected"))

        self.serve(device, scenario)


if __name__ == "__main__":
    unittest.main()
