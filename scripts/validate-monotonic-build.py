#!/usr/bin/env python3
"""Validate that a new build number is strictly greater than all builds in a Sparkle appcast (P1-1).

Fail-closed: rejects equal, lower, unparseable, or missing appcast.

Usage:
    python3 scripts/validate-monotonic-build.py --new-build 42 --appcast-path build/appcast.xml
"""

import argparse
import sys
import xml.etree.ElementTree as ET


def get_max_build_from_appcast(appcast_path: str) -> int | None:
    """Extract the maximum build number from an appcast file.
    
    Returns the max build number (as int) if found, None if no builds exist or parse error.
    """
    try:
        tree = ET.parse(appcast_path)
        root = tree.getroot()
        builds = []
        ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
        
        # Find all enclosure elements with a sparkle:version attribute
        for enclosure in root.findall(".//enclosure[@{http://www.andymatuschak.org/xml-namespaces/sparkle}version]"):
            version_str = enclosure.get("{http://www.andymatuschak.org/xml-namespaces/sparkle}version")
            if version_str and version_str.isdigit():
                builds.append(int(version_str))
        
        return max(builds) if builds else None
    except Exception as e:
        print(f"ERROR: Failed to parse appcast {appcast_path}: {e}", file=sys.stderr)
        return None


def validate_monotonic_build(new_build: int, appcast_path: str) -> bool:
    """Validate that new_build > max build in appcast. Fail-closed."""
    max_existing = get_max_build_from_appcast(appcast_path)
    
    if max_existing is None:
        print(f"ERROR: Could not extract any valid builds from {appcast_path}", file=sys.stderr)
        return False
    
    if new_build <= max_existing:
        print(
            f"ERROR: New build {new_build} must be > max existing build {max_existing}",
            file=sys.stderr,
        )
        return False
    
    print(f"OK: New build {new_build} > max existing {max_existing}")
    return True


def validate_monotonic_build_with_flag(new_build: int, appcast_path: str, allow_first_release: bool) -> bool:
    """Wrapper for validate_monotonic_build that handles --allow-first-release flag."""
    max_existing = get_max_build_from_appcast(appcast_path)
    
    # If appcast is missing or empty and flag is set, allow it
    if max_existing is None:
        if allow_first_release:
            print(f"OK: First release (build {new_build}) allowed with --allow-first-release")
            return True
        else:
            print(f"ERROR: Could not extract any valid builds from {appcast_path}", file=sys.stderr)
            return False
    
    # Normal validation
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
        description="Validate monotonic build number against Sparkle appcast (P1-1)"
    )
    parser.add_argument(
        "--new-build",
        required=True,
        type=int,
        help="The new build number to validate",
    )
    parser.add_argument(
        "--appcast-path",
        required=True,
        help="Path to the Sparkle appcast.xml file",
    )
    parser.add_argument(
        "--allow-first-release",
        action="store_true",
        help="Allow the first release (missing or empty appcast) without validation",
    )
    
    args = parser.parse_args()
    
    if not validate_monotonic_build_with_flag(args.new_build, args.appcast_path, args.allow_first_release):
        sys.exit(1)


if __name__ == "__main__":
    main()
