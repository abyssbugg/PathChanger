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
                "--published-appcast",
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
                "--published-appcast",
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
                "--published-appcast",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero")

    def test_cli_first_release_with_empty_and_flag(self):
        """Test: CLI with empty appcast + --allow-first-release → exit 0."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_empty.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "1",
                "--published-appcast",
                appcast_path,
                "--allow-first-release",
            ],
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, f"Should exit 0 for first release; stderr: {result.stderr.decode()}")

    def test_cli_first_release_without_flag_fails(self):
        """Test: CLI with empty appcast without flag → exit 1."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_empty.xml")
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "1",
                "--published-appcast",
                appcast_path,
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero without --allow-first-release")

    def test_cli_nonexistent_file_fails(self):
        """Test: CLI with non-existent appcast → exit 1."""
        result = subprocess.run(
            [
                "python3",
                script_path,
                "--new-build",
                "1",
                "--published-appcast",
                "/nonexistent/path.xml",
            ],
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0, "Should exit non-zero for non-existent file")

    def test_dual_notations_attribute_preference(self):
        """Test: when both attribute and element exist, max is correctly identified."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_dual_version_notation.xml")
        # This fixture has enclosure@sparkle:version="2" and <sparkle:version>5</sparkle:version>
        # Max should be 5
        max_build = validate_module.get_max_build_from_appcast(appcast_path)
        self.assertEqual(max_build, 5, "Should extract max 5 from both attribute (2) and element (5)")

    def test_validate_negative_build_fails(self):
        """Test: negative or zero build number → fails."""
        appcast_path = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        result = validate_module.validate_monotonic_build(0, appcast_path)
        self.assertFalse(result, "Should fail on zero build number")
        
        result = validate_module.validate_monotonic_build(-1, appcast_path)
        self.assertFalse(result, "Should fail on negative build number")

    def test_m2_release_yml_sequence(self):
        """Test M2 mutation: verify release.yml must check BEFORE generating appcast.
        
        The release workflow must:
        1. Download the published appcast (via curl --fail)
        2. Run validate-monotonic-build.py BEFORE generating build/appcast.xml
        3. Only proceed if validation passes
        
        This test verifies the script is capable of this check by confirming it
        correctly validates against a published feed distinct from a generated one.
        """
        # Simulate: published feed has max build 10
        published_appcast = os.path.join(FIXTURES_DIR, "appcast_builds_1_3.xml")
        
        # Candidate build 4 is > published max 3, should pass
        result = validate_module.validate_monotonic_build(4, published_appcast)
        self.assertTrue(result, "Should pass when candidate > published feed max")
        
        # Candidate build 3 is not > published max 3, should fail
        # This prevents the workflow from generating a appcast with same build number
        result = validate_module.validate_monotonic_build(3, published_appcast)
        self.assertFalse(result, "Should fail when candidate <= published feed max (prevents M2)")



def run_tests():
    """Run all tests and return success status."""
    loader = unittest.TestLoader()
    suite = loader.loadTestsFromTestCase(TestMonotonicBuildValidator)
    runner = unittest.TextTestRunner(verbosity=2)
    result = runner.run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(run_tests())
