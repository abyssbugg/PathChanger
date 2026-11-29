"""P0-2: no cached helper connection is reused across a transport change.

Loads the real scripts/location_bridge.py and drives its real DeviceConnection
(cache, switch, close and reply code) with fakes only where pymobiledevice3 lanes
would open. Run: python3 Tests/python/test_location_bridge_transport_switch.py
"""
import asyncio
import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# Never write bytecode for the script under test (stale same-size .pyc after a
# mutation restore was observed 2026-11-25).
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("location_bridge", ROOT / "scripts" / "location_bridge.py")
lb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lb)

UDID = "00008110-000A1B2C3D4E5F60"


class Stack:
    """Stands in for the connection's AsyncExitStack; logs its close."""

    def __init__(self, log, name, close_fails=False):
        self.log, self.name, self.close_fails = log, name, close_fails

    async def aclose(self):
        self.log.append(f"close {self.name}")
        if self.close_fails:
            raise OSError("tunnel did not close")


class Location:
    def __init__(self, log, name):
        self.log, self.name = log, name

    async def set(self, lat, lng):
        self.log.append(f"set via {self.name}")

    async def clear(self):
        self.log.append(f"clear via {self.name}")


def entry(log, name, measured, requested=None, close_fails=False):
    value = {
        "stack": Stack(log, name, close_fails), "provider": f"provider {name}",
        "dvt": object(), "location": Location(log, name),
        "channel": "userspaceRSD", "endpoint_class": "remoteServiceDiscovery",
        "physical_transport": measured,
    }
    if requested is not None:
        value["requested_transport"] = requested
    return value


def connection(log, opens_as):
    """A real DeviceConnection whose lanes open a fake connection measured as
    `opens_as[requested]`, and whose DVT proof always answers."""
    conn = lb.DeviceConnection()
    conn._initialized = True
    closed = []
    conn.on_connection_closed = closed.append
    conn.closed_keys = closed

    async def open_lanes(udid, cache_key, connection_type, failures, progress):
        name = f"new-{connection_type}"
        log.append(f"open {name}")
        conn._service_cache[cache_key] = entry(log, name, opens_as.get(connection_type, "unknown"))

    async def prove(cache_key, cached=None):
        return None

    conn._open_lanes = open_lanes
    conn._prove_dvt = prove
    return conn


def seeded(log, measured, requested=None, close_fails=False, opens_as=None):
    conn = connection(log, opens_as or {"USB": "USB", "Network": "Network", None: "USB"})
    conn._service_cache[conn._cache_key(UDID, None)] = entry(
        log, "old", measured, requested, close_fails)
    return conn


def run(coro):
    return asyncio.run(coro)


class TransportChange(unittest.TestCase):
    def test_same_measured_transport_is_reused(self):
        log = []
        conn = seeded(log, "USB")
        reply = run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertTrue(reply["success"], reply)
        self.assertEqual(log, ["set via old"])

    def test_change_closes_the_old_connection_before_opening_a_new_one(self):
        log = []
        conn = seeded(log, "Network")
        reply = run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertTrue(reply["success"], reply)
        self.assertEqual(log, ["close old", "open new-USB", "set via new-USB"])
        self.assertEqual(reply["physical_transport"], "USB")

    def test_change_the_other_way_also_switches(self):
        log = []
        conn = seeded(log, "USB")
        reply = run(conn.clear_location(UDID, connection_type="Network"))
        self.assertTrue(reply["success"], reply)
        self.assertEqual(log, ["close old", "open new-Network", "clear via new-Network"])

    def test_unconfirmed_close_is_reported_and_nothing_is_reused_or_opened(self):
        log = []
        conn = seeded(log, "Network", close_fails=True)
        reply = run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertFalse(reply["success"], reply)
        self.assertEqual(reply.get("code"), "transport_switch_close_unconfirmed")
        self.assertEqual(log, ["close old"], "no set over the old connection, no new open")
        self.assertNotIn(conn._cache_key(UDID, None), conn._service_cache)
        self.assertEqual(conn.closed_keys, [conn._cache_key(UDID, None)],
                         "held sessions over the old connection are forgotten")

    def test_after_an_unconfirmed_close_the_old_connection_is_never_used_again(self):
        log = []
        conn = seeded(log, "Network", close_fails=True)
        run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        reply = run(conn.set_location(1.0, 2.0, UDID, connection_type="Network"))
        self.assertTrue(reply["success"], reply)
        self.assertNotIn("set via old", log)
        self.assertEqual(log[-2:], ["open new-Network", "set via new-Network"])

    def test_unknown_measurement_is_checked_against_what_it_was_opened_for(self):
        log = []
        conn = seeded(log, "unknown", requested="Network")
        run(conn.set_location(1.0, 2.0, UDID, connection_type="Network"))
        self.assertEqual(log, ["set via old"], "same requested transport: reused")
        run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertEqual(log[1:], ["close old", "open new-USB", "set via new-USB"])

    def test_unknown_measurement_with_no_record_of_its_request_is_not_reused_for_a_pin(self):
        log = []
        conn = seeded(log, "unknown")
        run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertEqual(log, ["close old", "open new-USB", "set via new-USB"])

    def test_an_unpinned_request_reuses_whatever_is_open(self):
        log = []
        conn = seeded(log, "Network")
        run(conn.set_location(1.0, 2.0, UDID, connection_type=None))
        self.assertEqual(log, ["set via old"])

    def test_a_new_connection_records_the_transport_it_was_opened_for(self):
        log = []
        conn = connection(log, {"USB": "unknown"})
        run(conn.set_location(1.0, 2.0, UDID, connection_type="USB"))
        self.assertEqual(conn._service_cache[conn._cache_key(UDID, None)]["requested_transport"], "USB")


class ConnectStatusAndDDI(unittest.TestCase):
    def test_connect_switches_and_says_it_replaced_the_connection(self):
        log = []
        conn = seeded(log, "Network")
        reply = run(conn.connect_device(UDID, connection_type="USB"))
        self.assertTrue(reply["connected"], reply)
        self.assertTrue(reply["replaced"])
        self.assertEqual(reply["physical_transport"], "USB")
        self.assertEqual(log, ["close old", "open new-USB"])

    def test_connect_with_an_unconfirmed_close_fails_truthfully(self):
        log = []
        conn = seeded(log, "Network", close_fails=True)
        reply = run(conn.connect_device(UDID, connection_type="USB"))
        self.assertFalse(reply["connected"], reply)
        self.assertEqual(reply.get("code"), "transport_switch_close_unconfirmed")
        self.assertEqual(log, ["close old"])

    def test_status_never_reports_the_other_transport_as_connected_and_never_closes(self):
        log = []
        conn = seeded(log, "Network")
        reply = run(conn.connection_status(UDID, connection_type="USB"))
        self.assertFalse(reply["connected"], reply)
        self.assertEqual(log, [], "a status probe must not close a held connection")
        self.assertIn(conn._cache_key(UDID, None), conn._service_cache)

    def test_status_for_the_same_transport_is_connected(self):
        log = []
        conn = seeded(log, "USB")
        self.assertTrue(run(conn.connection_status(UDID, connection_type="USB"))["connected"])

    def test_ddi_never_uses_a_connection_over_the_other_transport(self):
        log = []
        conn = seeded(log, "Network")
        self.assertIsNone(conn._held_provider(UDID, "USB"))
        self.assertEqual(conn._held_provider(UDID, "Network"), "provider old")
        self.assertEqual(conn._held_provider(UDID, None), "provider old")


if __name__ == "__main__":
    unittest.main(verbosity=2)
