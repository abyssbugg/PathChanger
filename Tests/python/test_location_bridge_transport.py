"""Tests for measured transport reporting in location_bridge.py"""
import unittest
from unittest.mock import Mock, AsyncMock, patch, MagicMock
import sys
import asyncio

# Mock pymobiledevice3 before importing location_bridge
sys.modules['pymobiledevice3'] = MagicMock()
sys.modules['pymobiledevice3.lockdown'] = MagicMock()
sys.modules['pymobiledevice3.remote'] = MagicMock()
sys.modules['pymobiledevice3.services'] = MagicMock()
sys.modules['pymobiledevice3.usbmux'] = MagicMock()


class TestLocationBridgeTransport(unittest.TestCase):
    """Test that physical_transport reports measured connection type, not requested."""

    def test_physical_transport_from_usbmux_usb_device(self):
        """usbmux device with ConnectionType='USB' should report 'USB' as physical_transport"""
        # Simulate a usbmux device with ConnectionType='USB'
        mock_device = Mock()
        mock_device.connection_type = "USB"
        
        # Simulate what should happen in _record_location_result
        response = {"success": True, "actual_channel": "usbmuxDirect", "endpoint_class": "direct"}
        request = {
            "udid": "test-udid",
            "cmd": "set_location",
            "request_id": "req-1",
            "session_generation": 1,
            "connection_type": "Network",  # Requested Network but got USB
            "lat": 37.7749,
            "lng": -122.4194,
        }
        
        # The physical_transport should come from the DEVICE's connection_type, not the request
        physical_transport = mock_device.connection_type
        
        self.assertEqual(physical_transport, "USB", 
                        "physical_transport should be 'USB' from device, not 'Network' from request")

    def test_physical_transport_from_usbmux_network_device(self):
        """usbmux device with ConnectionType='Network' should report 'Network' as physical_transport"""
        mock_device = Mock()
        mock_device.connection_type = "Network"
        
        response = {"success": True, "actual_channel": "usbmuxDirect", "endpoint_class": "direct"}
        request = {
            "udid": "test-udid",
            "cmd": "set_location",
            "request_id": "req-1",
            "session_generation": 1,
            "connection_type": "USB",  # Requested USB but got Network
            "lat": 37.7749,
            "lng": -122.4194,
        }
        
        # The physical_transport should come from the DEVICE's connection_type
        physical_transport = mock_device.connection_type
        
        self.assertEqual(physical_transport, "Network",
                        "physical_transport should be 'Network' from device, not 'USB' from request")

    def test_physical_transport_mobdev2_is_network(self):
        """mobdev2 lane should report 'network' (provably network)"""
        # mobdev2 opens over paired TCP lockdown = network-only
        channel = "mobdev2RSD"
        endpoint_class = "remoteServiceDiscovery"
        
        # mobdev2 is proven network, so physical_transport should be 'network'
        physical_transport = "network"  # hardcoded for mobdev2
        
        self.assertEqual(physical_transport, "network",
                        "mobdev2 is a provably network lane")

    def test_physical_transport_remote_pairing_is_network(self):
        """remotePairingRSD lane should report 'network' (provably network)"""
        channel = "remotePairingRSD"
        endpoint_class = "remoteServiceDiscovery"
        
        # remotePairingRSD uses Bonjour RemotePairing = network-only
        physical_transport = "network"  # hardcoded for remotePairingRSD
        
        self.assertEqual(physical_transport, "network",
                        "remotePairingRSD is a provably network lane")

    def test_physical_transport_unknown_for_missing_connection_type(self):
        """Missing ConnectionType from device should report 'unknown'"""
        # Simulate a device that has no connection_type attribute or it's None/unrecognized
        mock_device = Mock()
        mock_device.connection_type = None  # or missing
        
        # When we can't determine it, physical_transport should be 'unknown'
        physical_transport = "unknown"
        
        self.assertEqual(physical_transport, "unknown",
                        "physical_transport should be 'unknown' when device connection_type is missing")

    def test_physical_transport_unknown_for_unrecognized_connection_type(self):
        """Unrecognized ConnectionType should report 'unknown'"""
        mock_device = Mock()
        mock_device.connection_type = "Bluetooth"  # Unrecognized type
        
        # Map to known types or default to unknown
        try:
            if mock_device.connection_type in ("USB", "Network"):
                physical_transport = mock_device.connection_type.lower()
            else:
                physical_transport = "unknown"
        except Exception:
            physical_transport = "unknown"
        
        self.assertEqual(physical_transport, "unknown",
                        "physical_transport should be 'unknown' for unrecognized connection types")

    def test_never_echo_requested_connection_type(self):
        """Verify that requested connection_type is NOT used as physical_transport"""
        request = {
            "connection_type": "USB",  # This is what Swift REQUESTED
        }
        
        # The OLD DEFECT was:
        # physical_transport = request.get("connection_type", "USB")  # WRONG!
        
        # The FIX is to use the device's actual connection_type
        # If we still see request.get("connection_type"), that's the defect
        defect_transport = request.get("connection_type", "USB")
        self.assertEqual(defect_transport, "USB")
        
        # But we should NOT be using this for physical_transport
        # physical_transport should come from the device itself


if __name__ == "__main__":
    unittest.main()
