#!/usr/bin/env python3
"""W1 convergence lock — JSON lockfile and pin-source parity (F-22).

Replaces the previous regex lockfile matching. This validator:

  1. Extracts the Sparkle pin from every authored source — Package.swift
     (``exact: "X.Y.Z"``), project.yml (``exactVersion: X.Y.Z``), both GitHub
     release workflows, and .circleci/config.yml (``SPARKLE_VERSION: "X.Y.Z"``)
     — and requires they all agree.
  2. Parses BOTH Package.resolved files as JSON (root lockfile is schema v2, the
     Xcode wrapper's is schema v3 — both expose a top-level ``pins`` list), finds
     the Sparkle pin in each, and requires ``state.version`` to equal the agreed
     pin and ``state.revision`` to be a 40-hex commit id.
  3. Requires the two lockfiles to CONVERGE: identical pin sets on
     (identity, version, revision). Same version with different revisions is
     still drift — the whole point of the W1 lock is that SwiftPM and the
     Xcode wrapper resolve the same bits.

Exit status: 0 = all checks passed (three PASS lines printed), 1 = validation
failure (FAIL line on stderr). Tool/parse errors are validation failures —
fail closed.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

PACKAGE_SWIFT = "Package.swift"
PROJECT_YML = "project.yml"
ROOT_RESOLVED = "Package.resolved"
WRAPPER_RESOLVED = (
    "PathChanger.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
)
WORKFLOWS = (
    ".github/workflows/release.yml",
    ".github/workflows/release-validation.yml",
    ".circleci/config.yml",
)

SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
REVISION_RE = re.compile(r"^[0-9a-f]{40}$")
SPARKLE_IDENTITY_RE = re.compile(r"sparkle", re.IGNORECASE)
SPARKLE_LOCATION_RE = re.compile(r"sparkle-project/sparkle", re.IGNORECASE)


class ValidationError(Exception):
    """A fail-closed validation failure."""


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        raise ValidationError(f"cannot read {path}: {error}") from error


def _first_group(pattern: str, text: str, label: str) -> str:
    match = re.search(pattern, text, re.MULTILINE)
    if not match:
        raise ValidationError(f"{label}: no match for /{pattern}/")
    return match.group(1)


def extract_pin_sources(root: Path) -> dict[str, str]:
    """Return {source_label: pinned_version} from every authored pin source."""
    pins: dict[str, str] = {}

    package_swift = _read(root / PACKAGE_SWIFT)
    # Sparkle's dependency line carries `exact: "X.Y.Z"`; anchor on the Sparkle
    # URL so an unrelated exact pin elsewhere cannot satisfy this check.
    pins["Package.swift"] = _first_group(
        r"sparkle-project/Sparkle[^\n]*?exact:\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"",
        package_swift,
        "Package.swift",
    )

    project_yml = _read(root / PROJECT_YML)
    pins["project.yml"] = _first_group(
        r"exactVersion:\s*\"?([0-9]+\.[0-9]+\.[0-9]+)\"?",
        project_yml,
        "project.yml",
    )

    for workflow in WORKFLOWS:
        text = _read(root / workflow)
        pins[workflow] = _first_group(
            r"SPARKLE_VERSION:\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"",
            text,
            workflow,
        )
    return pins


def load_resolved(path: Path, label: str) -> list[dict]:
    try:
        data = json.loads(_read(path))
    except json.JSONDecodeError as error:
        raise ValidationError(f"{label}: invalid JSON ({error})") from error
    pins = data.get("pins") if isinstance(data, dict) else None
    if not isinstance(pins, list):
        raise ValidationError(f"{label}: no top-level 'pins' array (schema drift?)")
    return pins


def find_sparkle_pin(pins: list[dict], label: str) -> dict:
    matches = [
        pin
        for pin in pins
        if isinstance(pin, dict)
        and (
            SPARKLE_IDENTITY_RE.search(str(pin.get("identity", "")))
            or SPARKLE_LOCATION_RE.search(str(pin.get("location", "")))
        )
    ]
    if len(matches) != 1:
        raise ValidationError(
            f"{label}: expected exactly one Sparkle pin, found {len(matches)}"
        )
    return matches[0]


def pin_tuple(pin: dict) -> tuple[str, str, str]:
    state = pin.get("state") or {}
    return (
        str(pin.get("identity", "")),
        str(state.get("version", "")),
        str(state.get("revision", "")),
    )


def validate(root: Path) -> list[str]:
    """Run all convergence checks; return PASS messages or raise ValidationError."""
    passes: list[str] = []

    # 1. Pin sources agree.
    pin_sources = extract_pin_sources(root)
    versions = set(pin_sources.values())
    if len(versions) != 1:
        detail = ", ".join(f"{k}={v}" for k, v in sorted(pin_sources.items()))
        raise ValidationError(f"Sparkle pin drift across sources: {detail}")
    pinned = versions.pop()
    if not SEMVER_RE.match(pinned):
        raise ValidationError(f"Sparkle pin is not MAJOR.MINOR.PATCH: {pinned!r}")
    passes.append(
        "Sparkle pin agrees across Package.swift, project.yml, release.yml, "
        f"release-validation.yml and .circleci/config.yml ({pinned})"
    )

    # 2. Both lockfiles parse as JSON and pin Sparkle at the agreed version
    #    with a well-formed revision.
    resolved_paths = {
        "root Package.resolved": root / ROOT_RESOLVED,
        "Xcode wrapper Package.resolved": root / WRAPPER_RESOLVED,
    }
    sparkle_pins: dict[str, dict] = {}
    for label, path in resolved_paths.items():
        pins = load_resolved(path, label)
        sparkle = find_sparkle_pin(pins, label)
        state = sparkle.get("state") or {}
        version = str(state.get("version", ""))
        revision = str(state.get("revision", ""))
        if version != pinned:
            raise ValidationError(
                f"{label}: Sparkle version {version} != pinned {pinned}"
            )
        if not REVISION_RE.match(revision):
            raise ValidationError(
                f"{label}: Sparkle revision is not a 40-hex commit id: {revision!r}"
            )
        sparkle_pins[label] = sparkle
    revisions = {pin_tuple(p)[2] for p in sparkle_pins.values()}
    if len(revisions) != 1:
        detail = ", ".join(
            f"{label}={pin_tuple(p)[2]}" for label, p in sorted(sparkle_pins.items())
        )
        raise ValidationError(f"Sparkle revision drift between lockfiles: {detail}")
    passes.append(
        "root Package.resolved (v2) and Xcode wrapper Package.resolved (v3) "
        f"both parse as JSON and pin Sparkle {pinned} @ {revisions.pop()}"
    )

    # 3. Full pin-set convergence: identical (identity, version, revision)
    #    tuples across both lockfiles — version agreement alone is not enough.
    pin_sets = {
        label: sorted(pin_tuple(pin) for pin in load_resolved(path, label))
        for label, path in resolved_paths.items()
    }
    if pin_sets["root Package.resolved"] != pin_sets["Xcode wrapper Package.resolved"]:
        raise ValidationError(
            "Package.resolved pin sets diverge between SwiftPM and Xcode wrapper "
            "lockfiles (identity/version/revision)"
        )
    count = len(pin_sets["root Package.resolved"])
    passes.append(
        f"both Package.resolved files converge: {count} pin(s) identical on "
        "identity+version+revision"
    )

    return passes


def main() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT
    try:
        for message in validate(root):
            print(f"PASS: {message}")
        return 0
    except ValidationError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
