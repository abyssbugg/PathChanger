#!/usr/bin/env python3
"""
Test suite for scripts/validate-monotonic-build.py (P1-1).

Tests cover:
1. Greater passes (new build > max existing)
2. Equal fails (new build == max existing)
3. Lower fails (new build < max existing)
4. Non-integer candidate fails
5. Unparsable appcast fails
6. Non-integer entry fails
7. Both version notations (attribute + element)
8. Missing appcast fails without flag / passes with flag
9. Empty appcast (no entries)
10. Non-existent appcast file
11. First release with flag
"""

import sys
import os
import unittest
import subprocess
import tempfile
import importlib.util

# Import the script module using importlib (filename has dashes)
script_path = os.path.join(
    os.path.dirname(__file__), "..", "..", "scripts", "validate-monotonic-build.py"
)
spec = importlib.util.spec_from_file_location("validate_monotonic_build", script_path)
validate_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validate_module)

FIXTURES_DIR = os.path.join(os.path.dirname(__file__), "fixtures")


class TestMonotonicBuildValidator(unittest.TestCase):
    """Test the monotonic build validator."""

    def test_greater_passes(self):
        """Test: new build 4 > max existing build 3 → passes."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = validate_module.validate_monotonic_build(4, appcast_path)
        self.assertTrue(result, "Build 4 should pass against max build 3")

    def test_equal_fails(self):
        """Test: new build 3 == max existing build 3 → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = validate_module.validate_monotonic_build(3, appcast_path)
        self.assertFalse(result, "Build 3 should fail when equal to max build 3")

    def test_lower_fails(self):
        """Test: new build 2 < max existing build 3 → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = validate_module.validate_monotonic_build(2, appcast_path)
        self.assertFalse(result, "Build 2 should fail when lower than max build 3")

    def test_both_version_notations(self):
        """Test: parser handles both sparkle:version attribute and <sparkle:version> element."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_dual_version_notation.xml")
        # appcast has builds 2 (attribute) and 5 (element), max is 5
        result = validate_module.validate_monotonic_build(6, appcast_path)
        self.assertTrue(result, "Build 6 should pass against max build 5 from dual notation appcast")

    def test_unparsable_xml_fails(self):
        """Test: unparsable XML → returns False."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_unparsable.xml")
        result = validate_module.validate_monotonic_build(1, appcast_path)
        self.assertFalse(result, "Should fail on unparsable XML")

    def test_non_integer_entry_fails(self):
        """Test: appcast with non-integer version entry → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_non_integer_version.xml")
        # Version is "1.0.0" (non-integer), so get_max_build_from_appcast returns None
        result = validate_module.validate_monotonic_build(1, appcast_path)
        self.assertFalse(result, "Should fail when no valid integer builds found")

    def test_empty_appcast_fails(self):
        """Test: appcast with no entries → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_empty.xml")
        result = validate_module.validate_monotonic_build(1, appcast_path)
        self.assertFalse(result, "Should fail on empty appcast")

    def test_nonexistent_appcast_fails(self):
        """Test: non-existent appcast file → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "nonexistent_appcast.xml")
        result = validate_module.validate_monotonic_build(1, appcast_path)
        self.assertFalse(result, "Should fail on non-existent appcast")

    def test_get_max_build_from_appcast(self):
        """Test: get_max_build_from_appcast extracts correct max."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        max_build = validate_module.get_max_build_from_appcast(appcast_path)
        self.assertEqual(max_build, 3, "Should extract max build 3 from appcast with builds 1, 3")

    def test_get_max_build_non_integer_returns_none(self):
        """Test: get_max_build_from_appcast with non-integer entries returns None."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_non_integer_version.xml")
        max_build = validate_module.get_max_build_from_appcast(appcast_path)
        self.assertIsNone(max_build, "Should return None when no integer builds found")

    def test_get_max_build_empty_appcast_returns_none(self):
        """Test: get_max_build_from_appcast on empty appcast returns None."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_empty.xml")
        max_build = validate_module.get_max_build_from_appcast(appcast_path)
        self.assertIsNone(max_build, "Should return None for empty appcast")

    def test_cli_greater_passes(self):
        """Test: CLI invocation with build > max → exit 0."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "4",
                "--appcast-path",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, f"Should exit 0; stderr: {result.stderr.decode()}")

    def test_cli_equal_fails(self):
        """Test: CLI invocation with build == max → exit 1."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "3",
                "--appcast-path",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero")

    def test_cli_lower_fails(self):
        """Test: CLI invocation with build < max → exit 1."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "2",
                "--appcast-path",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero")

    def test_cli_non_integer_build_fails(self):
        """Test: CLI with non-integer --new-build → exit 1 (argparse error)."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "not_a_number",
                "--appcast-path",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero on non-integer build")

    def test_first_release_without_flag_fails(self):
        """Test: missing appcast without --allow-first-release → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "nonexistent_appcast.xml")
        result = validate_module.validate_monotonic_build(1, appcast_path)
        self.assertFalse(result, "Should fail on first release without flag")

    def test_first_release_with_flag_passes_via_cli(self):
        """Test: CLI with --allow-first-release for missing appcast → exit 0."""
        appcast_path = os.path.join(FIXTURES_DIR, "nonexistent_appcast.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "1",
                "--appcast-path",
                appcast_path,
                "--allow-first-release",
            ],
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, f"Should exit 0 with --allow-first-release; stderr: {result.stderr.decode()}")

    def test_first_release_with_flag_on_empty_appcast_passes_via_cli(self):
        """Test: CLI with --allow-first-release on empty appcast → exit 0."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_empty.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "1",
                "--appcast-path",
                appcast_path,
                "--allow-first-release",
            ],
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, f"Should exit 0 with --allow-first-release on empty appcast; stderr: {result.stderr.decode()}")


if __name__ == "__main__":
    # Run with verbose output
    unittest.main(verbosity=2)

    def test_version_element_only(self):
        """Test: parser handles <sparkle:version> element without attribute."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_dual_element_only.xml")
        # appcast has build 5 (element only, no attribute), so build 6 should pass
        result = validate_module.validate_monotonic_build(6, appcast_path)
        self.assertTrue(result, "Build 6 should pass against build 5 from element-only appcast")

    def test_version_element_only_fails_on_lower(self):
        """Test: parser catches build from <sparkle:version> element."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_dual_element_only.xml")
        # appcast has build 5 (element), build 4 should fail
        result = validate_module.validate_monotonic_build(4, appcast_path)
        self.assertFalse(result, "Build 4 should fail against build 5 from element")
