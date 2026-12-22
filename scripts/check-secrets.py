#!/usr/bin/env python3
"""Scan repository source and test files for hardcoded credential assignments (BL-032).

Replaces the inline CircleCI grep that previously passed `--exclude-dir=Tests`, so
committed credentials inside `Tests/` cannot evade scanning. Only explicitly
enumerated synthetic test fixtures under `Tests/` are allowlisted; no allowlist
entry ever applies outside `Tests/`. Never prints matched secret values or absolute
host paths.

Exit codes:
  0  Clean (no unallowlisted potential secrets found)
  1  One or more unallowlisted potential secrets found
  2  I/O, traversal, or CLI error (fail-closed)
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

INCLUDED_SUFFIXES = frozenset({
    ".swift",
    ".json",
    ".plist",
    ".py",
    ".sh",
    ".yml",
    ".yaml",
    ".entitlements",
})
EXCLUDED_DIRS = frozenset({".git", ".build"})

# Exact parity (and superset for opposite inner quotes) with the previous CircleCI
# security-scan regex, including horizontal/non-newline whitespace (\r, \f, \v).
SECRET_RE = re.compile(
    r"(api[_-]?key|secret|password|token)[ \t\r\f\v]*[:=][ \t\r\f\v]*"
    r"(?:'([^'\n]+)'|\"([^\"\n]+)\"|['\"]([^'\"\n]+)['\"])"
)

# Narrow per-file allowlist restricted strictly to synthetic fixtures under Tests/.
# Key: (repo-relative POSIX path, matched kind, matched literal value).
ALLOWLISTED_TEST_FIXTURES: frozenset[tuple[str, str, str]] = frozenset({
    # Design-system color token names in AccessibilityTests.swift (not auth tokens).
    ("Tests/PathChangerTests/AccessibilityTests.swift", "token", "neutral100"),
    ("Tests/PathChangerTests/AccessibilityTests.swift", "token", "neutral400"),
    ("Tests/PathChangerTests/AccessibilityTests.swift", "token", "neutral500"),
    ("Tests/PathChangerTests/AccessibilityTests.swift", "token", "neutral600"),
    # Synthetic local Unix-socket helper auth tokens in PersistentLocationBridgeTests.swift.
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "secret-token"),
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "t"),
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "test-helper-token"),
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "tok"),
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "tok-big"),
    ("Tests/PathChangerTests/PersistentLocationBridgeTests.swift", "token", "tok-collide"),
})


def is_allowlisted_test_fixture(rel_posix: str, kind: str, value: str) -> bool:
    if not rel_posix.startswith("Tests/"):
        return False
    return (rel_posix, kind, value) in ALLOWLISTED_TEST_FIXTURES


def _relative_label(raw_path: str | None, root_resolved: Path) -> str:
    if not raw_path:
        return "<root>"
    try:
        return Path(raw_path).resolve().relative_to(root_resolved).as_posix()
    except ValueError:
        return Path(raw_path).name or "<root>"


def _scan_file(file_path: Path, rel_posix: str) -> tuple[list[tuple[str, int]], str | None]:
    hits: list[tuple[str, int]] = []
    try:
        # Stream line by line with newline="\n" so large files never exhaust memory
        # and embedded \r/\f/\v characters cannot split a secret assignment across lines.
        with file_path.open("r", encoding="utf-8", errors="surrogateescape", newline="\n") as handle:
            for lineno, line in enumerate(handle, start=1):
                for match in SECRET_RE.finditer(line):
                    kind = match.group(1)
                    value = match.group(2) if match.group(2) is not None else (
                        match.group(3) if match.group(3) is not None else match.group(4)
                    )
                    if not is_allowlisted_test_fixture(rel_posix, kind, value):
                        hits.append((rel_posix, lineno))
                        break
    except OSError as exc:
        return [], f"{rel_posix}: {type(exc).__name__}"
    return hits, None


def scan_repository(root: Path) -> tuple[list[tuple[str, int]], list[str]]:
    hits: list[tuple[str, int]] = []
    errors: list[str] = []
    try:
        root_resolved = root.resolve()
    except OSError as exc:
        return [], [f"--root: {type(exc).__name__}"]
    if not root_resolved.is_dir():
        return [], ["--root: NotADirectoryError"]

    def _on_walk_error(exc: OSError) -> None:
        label = _relative_label(getattr(exc, "filename", None), root_resolved)
        errors.append(f"{label}: {type(exc).__name__}")

    for dirpath, dirnames, filenames in os.walk(
        root_resolved, followlinks=False, onerror=_on_walk_error
    ):
        dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDED_DIRS)
        current_dir = Path(dirpath)
        for name in sorted(filenames):
            file_path = current_dir / name
            if file_path.suffix not in INCLUDED_SUFFIXES or file_path.is_symlink():
                continue
            rel_posix = file_path.relative_to(root_resolved).as_posix()
            file_hits, file_error = _scan_file(file_path, rel_posix)
            hits.extend(file_hits)
            if file_error is not None:
                errors.append(file_error)
    return hits, errors


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Scan repository files (including Tests/) for potential secrets.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory to scan (default: parent of scripts/)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    hits, errors = scan_repository(args.root)
    if errors:
        for error in errors:
            print(f"check-secrets: error reading {error}", file=sys.stderr)
        return 2
    if hits:
        for rel_posix, lineno in hits:
            print(f"{rel_posix}:{lineno}")
        print("Potential secrets detected at the locations listed above (values not printed)")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
