"""AUD2-10(a): scripts/verify_bridge_lane.py still matches the helper it drives.

verify_bridge_lane.py is an owner-supervised, device-mutating dev tool: it sets a
real location on a phone. This test never imports or runs it. It parses both
scripts and checks that every helper name and call shape the tool relies on still
exists in scripts/location_bridge.py.
Run: python3 -m unittest discover -s Tests/python -p test_verify_bridge_lane_drift.py
"""
import ast
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HELPER = ast.parse((ROOT / "scripts" / "location_bridge.py").read_text(encoding="utf-8"))
TOOL = ast.parse((ROOT / "scripts" / "verify_bridge_lane.py").read_text(encoding="utf-8"))


def top_level_names(tree):
    names = set()
    for node in tree.body:
        if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            names.add(node.name)
        elif isinstance(node, ast.Assign):
            names.update(t.id for t in node.targets if isinstance(t, ast.Name))
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            names.add(node.target.id)
    return names


def helper_methods():
    for node in HELPER.body:
        if isinstance(node, ast.ClassDef) and node.name == "DeviceConnection":
            return {f.name: f for f in node.body if isinstance(f, (ast.FunctionDef, ast.AsyncFunctionDef))}
    return {}


def calls_to(tree, attribute):
    return [
        node for node in ast.walk(tree)
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == attribute
    ]


class VerifyBridgeLaneDriftTests(unittest.TestCase):
    def test_every_imported_helper_name_exists(self):
        imported = [
            alias.name for node in TOOL.body
            if isinstance(node, ast.ImportFrom) and node.module == "location_bridge"
            for alias in node.names
        ]
        self.assertEqual(sorted(imported), ["DEVICE_OPERATION_TIMEOUT_SECONDS", "DeviceConnection"])
        self.assertTrue(set(imported) <= top_level_names(HELPER), imported)

    def test_the_device_connection_methods_keep_their_shape(self):
        methods = helper_methods()
        self.assertIsInstance(methods.get("_lazy_import"), ast.FunctionDef, "_lazy_import is called without await")
        service = methods.get("_get_or_create_service")
        self.assertIsInstance(service, ast.AsyncFunctionDef)
        self.assertEqual([a.arg for a in service.args.args][:3], ["self", "udid", "connection_type"])
        returns = [n.value for n in ast.walk(service) if isinstance(n, ast.Return) and n.value is not None]
        self.assertTrue(returns)
        self.assertTrue(all(isinstance(r, ast.Tuple) and len(r.elts) == 4 for r in returns), "the tool unpacks four values")
        self.assertIsInstance(methods.get("close_all"), ast.AsyncFunctionDef)

    def test_the_tool_calls_the_helper_the_way_the_server_does(self):
        tool_calls = calls_to(TOOL, "_get_or_create_service")
        self.assertEqual(len(tool_calls), 1)
        self.assertEqual(len(tool_calls[0].args), 2, "udid and connection type, positional")
        unpack = [
            node for node in ast.walk(TOOL)
            if isinstance(node, ast.Assign) and isinstance(node.value, ast.Await)
            and node.value.value is tool_calls[0]
        ]
        self.assertEqual(len(unpack), 1)
        self.assertIsInstance(unpack[0].targets[0], ast.Tuple)
        self.assertEqual(len(unpack[0].targets[0].elts), 4)
        server_calls = calls_to(HELPER, "_get_or_create_service")
        self.assertTrue(any(len(c.args) == 2 for c in server_calls), "the server's set_location uses the same call")
        self.assertTrue(calls_to(TOOL, "_lazy_import"))
        self.assertTrue(calls_to(TOOL, "close_all"))

    def test_the_device_call_stays_bounded(self):
        waits = calls_to(TOOL, "wait_for")
        self.assertEqual(len(waits), 1)
        inner, timeout = waits[0].args
        self.assertIsInstance(inner, ast.Call)
        self.assertEqual(inner.func.attr, "set")
        self.assertIsInstance(timeout, ast.Name)
        self.assertEqual(timeout.id, "DEVICE_OPERATION_TIMEOUT_SECONDS")


if __name__ == "__main__":
    unittest.main()
