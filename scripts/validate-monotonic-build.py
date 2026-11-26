#!/usr/bin/env python3
"""Validate that a new build number is strictly greater than all builds in a Sparkle appcast (P1-1).

Fail-closed: rejects equal, lower, unparseable, or missing appcast.

Reads BOTH enclosure@sparkle:version attributes AND <sparkle:version> elements.

Usage:
    python3 scripts/validate-monotonic-build.py --new-build 42 --published-appcast path/to/published.xml
    
    # For first release when published feed provably does not exist (HTTP 404):
    python3 scripts/validate-monotonic-build.py --new-build 1 --published-appcast /dev/null --allow-first-release
"""

import argparse
import sys
import xml.etree.ElementTree as ET


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def get_max_build_from_appcast(appcast_path: str) -> int | None:
    """Extract the maximum build number from an appcast file.
    
    Reads BOTH:
    - enclosure@sparkle:version attributes
    - <sparkle:version> elements
    
    Returns the max build number (as int) if found, None if no valid integer builds exist or parse error.
    
    Fail-closed: any parse error returns None (not False, to distinguish from "no builds found").
    """
    try:
        tree = ET.parse(appcast_path)
        root = tree.getroot()
        builds = []
        
        # Register namespace to avoid prefixing issues
        ET.register_namespace("sparkle", SPARKLE_NS)
        
        # Strategy 1: Find all enclosure elements with sparkle:version attribute
        for enclosure in root.findall(".//enclosure"):
            # Try to get the sparkle:version attribute using the full namespace URI
            version_str = enclosure.get(f"{{{SPARKLE_NS}}}version")
            if version_str and version_str.isdigit():
                builds.append(int(version_str))
        
        # Strategy 2: Find all <sparkle:version> elements (not attributes)
        # These can appear as direct child elements or deeper
        for version_elem in root.findall(f".//{{{SPARKLE_NS}}}version"):
            version_str = version_elem.text
            if version_str and version_str.isdigit():
                builds.append(int(version_str))
        
        return max(builds) if builds else None
    except Exception as e:
        # Fail-closed: any parse error (bad XML, file not found, etc.)
        print(f"ERROR: Failed to parse appcast {appcast_path}: {e}", file=sys.stderr)
        return None


def validate_monotonic_build(new_build: int, appcast_path: str, allow_first_release: bool = False) -> bool:
    """Validate that new_build > max build in appcast. Fail-closed.
    
    Args:
        new_build: The candidate build number (must be integer)
        appcast_path: Path to the published appcast XML file
        allow_first_release: If True, allow new_build when appcast has no valid builds
                           ONLY if the file provably does not exist (empty path like /dev/null with 404 signal)
    
    Returns:
        True if validation passes, False otherwise (fail-closed).
    """
    # Validate new_build is an integer
    if not isinstance(new_build, int) or new_build < 1:
        print(f"ERROR: new_build must be a positive integer, got {new_build}", file=sys.stderr)
        return False
    
    max_existing = get_max_build_from_appcast(appcast_path)
    
    # No builds found in appcast
    if max_existing is None:
        if allow_first_release:
            # Only allow first release if explicitly flagged
            # The caller is responsible for ensuring this is truly a first release
            # (e.g., by getting HTTP 404 on the published feed URL)
            print(f"OK: First release (--allow-first-release), new build {new_build}")
            return True
        else:
            print(
                f"ERROR: Could not extract any valid integer builds from {appcast_path}. "
                f"Use --allow-first-release only when the published feed provably does not exist (HTTP 404).",
                file=sys.stderr,
            )
            return False
    
    if new_build <= max_existing:
        print(
            f"ERROR: New build {new_build} must be > max existing build {max_existing}",
            file=sys.stderr,
        )
        return False
    
    print(f"OK: New build {new_build} > max existing {max_existing}")
    return True


def main():
    parser = argparse.ArgumentParser(
        description="Validate monotonic build number against Sparkle appcast (P1-1)",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Validate against published feed (must have been downloaded via curl --fail)
  python3 scripts/validate-monotonic-build.py --new-build 42 --published-appcast /path/to/published/appcast.xml
  
  # First release: download the published feed with 'curl --fail' first
  # On HTTP 404, pass /dev/null and use --allow-first-release
  curl --fail -o /tmp/published.xml 'https://github.com/abyssbugg/PathChanger/releases/latest/download/appcast.xml' || cp /dev/null /tmp/published.xml
  python3 scripts/validate-monotonic-build.py --new-build 1 --published-appcast /tmp/published.xml --allow-first-release
        """
    )
    parser.add_argument(
        "--new-build",
        required=True,
        type=int,
        help="The new build number to validate (must be positive integer)",
    )
    parser.add_argument(
        "--published-appcast",
        required=True,
        help="Path to the published Sparkle appcast.xml file (or /dev/null for first release)",
    )
    parser.add_argument(
        "--allow-first-release",
        action="store_true",
        help="Allow validation to pass when appcast has no builds (first release only)",
    )
    
    args = parser.parse_args()
    
    if not validate_monotonic_build(args.new_build, args.published_appcast, args.allow_first_release):
        sys.exit(1)


if __name__ == "__main__":
    main()
