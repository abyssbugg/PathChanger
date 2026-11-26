"""P0-1: the helper reports the MEASURED physical transport, never the request.

Loads the real scripts/location_bridge.py and drives its real lane, reply and
helper-record code with fakes injected where the module injects pymobiledevice3.
Run: python3 Tests/python/test_location_bridge_measured_transport.py
"""
import asyncio
import contextlib
import importlib.util
import json
import os
import tempfile
import types
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# Never write bytecode for the script under test: a mutation probe that keeps the
# byte length and lands in the same second as its restore would otherwise run a
# stale cached .pyc (observed 2026-11-25).
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("location_bridge", ROOT / "scripts" / "location_bridge.py")
lb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lb)


def lockdown(connection_type):
    """A lockdown client shaped like pymobiledevice3's UsbmuxLockdownClient."""
    mux = types.SimpleNamespace(connection_type=connection_type)
    return types.SimpleNamespace(service=types.SimpleNamespace(mux_device=mux))


@contextlib.asynccontextmanager
async def fake_module(_):
    yield types.SimpleNamespace(set=None, clear=None)


def connection():
    conn = lb.DeviceConnection()
    conn._dvt_module = fake_module
    conn._location_module = fake_module
    return conn


class MeasuredTransportMapping(unittest.TestCase):
    def test_usbmux_lanes_use_the_mux_device_connection_type(self):
        for channel in ("usbmuxDirect", "userspaceRSD"):
            self.assertEqual(lb._measured_transport_for(channel, "USB"), "USB")
            self.assertEqual(lb._measured_transport_for(channel, "Network"), "Network")

    def test_network_lanes_are_network(self):
        self.assertEqual(lb._measured_transport_for("mobdev2RSD", None), "Network")
        self.assertEqual(lb._measured_transport_for("remotePairingRSD", None), "Network")

    def test_unprovable_is_unknown_never_a_default_transport(self):
        self.assertEqual(lb._measured_transport_for("nativeRSD", "USB"), "unknown")
        for channel in ("usbmuxDirect", "userspaceRSD"):
            for value in (None, "", "Bluetooth", 3):
                self.assertEqual(lb._measured_transport_for(channel, value), "unknown")

    def test_mux_transport_reads_the_lockdown_and_survives_odd_objects(self):
        self.assertEqual(lb._mux_transport(lockdown("Network")), "Network")
        self.assertEqual(lb._mux_transport(object()), None)
        self.assertEqual(lb._mux_transport(types.SimpleNamespace(service=None)), None)


class LaneCacheEntries(unittest.TestCase):
    def test_usbmux_direct_records_the_device_type_not_the_request(self):
        conn = connection()

        async def fake_usbmux(**kwargs):
            return lockdown("Network")
        conn._lockdown_usb = fake_usbmux
        asyncio.run(conn._open_usbmux_direct("UDID", "key", "USB"))
        self.assertEqual(conn._service_cache["key"]["physical_transport"], "Network")

    def test_usbmux_direct_without_a_mux_device_is_unknown(self):
        conn = connection()

        async def fake_usbmux(**kwargs):
            return types.SimpleNamespace()
        conn._lockdown_usb = fake_usbmux
        asyncio.run(conn._open_usbmux_direct("UDID", "key", "Network"))
        self.assertEqual(conn._service_cache["key"]["physical_transport"], "unknown")

    def test_pinned_userspace_tunnel_records_the_lockdown_it_opened(self):
        conn = connection()
        module = types.SimpleNamespace()

        async def real_usbmux(serial=None, autopair=True, **kwargs):
            return lockdown("USB")
        module.create_using_usbmux = real_usbmux
        conn._userspace_tunnel_module = module

        class Tunnel:
            async def aopen(self):
                await module.create_using_usbmux(serial="UDID")
                return object()

            async def aclose(self):
                pass
        conn._userspace_tunnel_factory = lambda **kwargs: Tunnel()
        asyncio.run(conn._open_userspace_tunnel_cli_exact("UDID", "key", "Network"))
        self.assertEqual(conn._service_cache["key"]["physical_transport"], "USB")

    def test_preferred_rsd_native_backend_is_unknown(self):
        conn = connection()

        class NativeRemotedTunnel:
            pass

        class Tunnel:
            _handle = NativeRemotedTunnel()

            async def aopen(self):
                return object()

            async def aclose(self):
                pass
        conn._preferred_tunnel_factory = lambda **kwargs: Tunnel()
        asyncio.run(conn._open_preferred_rsd("UDID", "key", "Network"))
        self.assertEqual(conn._service_cache["key"]["physical_transport"], "unknown")


class Replies(unittest.TestCase):
    def _conn_with_entry(self, measured):
        conn = connection()
        conn._initialized = True

        class Location:
            async def set(self, lat, lng):
                pass

            async def clear(self):
                pass
        entry = {"stack": contextlib.AsyncExitStack(), "provider": object(), "dvt": object(),
                 "location": Location(), "channel": "usbmuxDirect", "endpoint_class": "direct"}
        if measured is not None:
            entry["physical_transport"] = measured

        async def cached_service(udid, connection_type=None, **kwargs):
            conn._service_cache[conn._cache_key(udid, connection_type)] = entry
            return entry["dvt"], entry["location"], entry["channel"], entry["endpoint_class"]
        conn._get_or_create_service = cached_service
        conn._lazy_import = lambda: True
        return conn

    def test_set_and_clear_replies_carry_the_measured_transport(self):
        conn = self._conn_with_entry("Network")
        reply = asyncio.run(conn.set_location(1.0, 2.0, "UDID", connection_type="USB"))
        self.assertEqual(reply["physical_transport"], "Network")
        reply = asyncio.run(conn.clear_location("UDID", connection_type="USB"))
        self.assertEqual(reply["physical_transport"], "Network")

    def test_reply_without_a_measurement_is_unknown(self):
        conn = self._conn_with_entry(None)
        reply = asyncio.run(conn.set_location(1.0, 2.0, "UDID", connection_type="USB"))
        self.assertEqual(reply["physical_transport"], "unknown")


class HelperRecord(unittest.TestCase):
    def _record(self, request, response):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "helper.json")
            # The real helper record exists and is owner-only before any result.
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "w") as handle:
                json.dump({}, handle)
            lb._record_location_result(path, request, response)
            with open(path) as handle:
                return json.load(handle)

    def _request(self, cmd="set_location", connection_type="USB"):
        request = {"cmd": cmd, "udid": "UDID", "request_id": "r1", "session_generation": 3,
                   "lat": 1.0, "lng": 2.0}
        if connection_type is not None:
            request["connection_type"] = connection_type
        return request

    def test_record_stores_measured_and_requested_separately(self):
        record = self._record(self._request(), {"success": True, "actual_channel": "usbmuxDirect",
                                                "endpoint_class": "direct",
                                                "physical_transport": "Network"})
        session = record["active_sessions"][0]
        self.assertEqual(session["physical_transport"], "Network")
        self.assertEqual(session["requested_transport"], "USB")
        self.assertEqual(record["recent_results"][-1]["physical_transport"], "Network")
        self.assertEqual(record["recent_results"][-1]["requested_transport"], "USB")

    def test_record_without_a_measurement_is_unknown_not_usb(self):
        record = self._record(self._request(connection_type=None),
                              {"success": True, "actual_channel": "usbmuxDirect",
                               "endpoint_class": "direct"})
        self.assertEqual(record["active_sessions"][0]["physical_transport"], "unknown")
        self.assertEqual(record["recent_results"][-1]["physical_transport"], "unknown")


if __name__ == "__main__":
    unittest.main()
