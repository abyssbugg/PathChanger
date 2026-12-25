#!/usr/bin/env python3
"""Negative self-test for scripts/validate_lockfiles.py (F-22).

Builds minimal fixture repository trees in a temp dir and proves the
convergence validator fails closed on every drift shape it exists to catch:
version drift, revision drift, pin-set divergence, malformed JSON, missing
Sparkle pin, and cross-source pin disagreement. Baseline fixture must pass.

Run: python3 scripts/test_validate_lockfiles.py
"""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location(
    "validate_lockfiles", ROOT / "scripts" / "validate_lockfiles.py"
)
vl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(vl)

REV_A = "a" * 40
REV_B = "b" * 40
PIN_VERSION = "2.8.1"

PASS_COUNT = 0
FAIL_COUNT = 0


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS: {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL: {name} {detail}")


def resolved_doc(version: int, pins: list[dict]) -> str:
    return json.dumps({"pins": pins, "version": version}, indent=2)


def sparkle_pin(version: str = PIN_VERSION, revision: str = REV_A) -> dict:
    return {
        "identity": "sparkle",
        "kind": "remoteSourceControl",
        "location": "https://github.com/sparkle-project/Sparkle",
        "state": {"revision": revision, "version": version},
    }


def other_pin() -> dict:
    return {
        "identity": "swift-argument-parser",
        "kind": "remoteSourceControl",
        "location": "https://github.com/apple/swift-argument-parser",
        "state": {"revision": "c" * 40, "version": "1.5.0"},
    }


def write_fixture(root: Path, *, root_resolved: str, wrapper_resolved: str,
                  release_yml_version: str = PIN_VERSION,
                  project_yml_version: str = PIN_VERSION,
                  circleci_yml_version: str = PIN_VERSION) -> None:
    (root / "Package.swift").write_text(
        '.package(url: "https://github.com/sparkle-project/Sparkle", exact: "'
        + PIN_VERSION + '")\n'
    )
    (root / "project.yml").write_text(f"packages:\n  Sparkle:\n    exactVersion: {project_yml_version}\n")
    wf = root / ".github" / "workflows"
    wf.mkdir(parents=True, exist_ok=True)
    (wf / "release.yml").write_text(f'env:\n  SPARKLE_VERSION: "{release_yml_version}"\n')
    (wf / "release-validation.yml").write_text(f'env:\n  SPARKLE_VERSION: "{release_yml_version}"\n')
    cci = root / ".circleci"
    cci.mkdir(parents=True, exist_ok=True)
    cci_cfg = (
        "jobs:\n  release-validation:\n    environment:\n"
        f'      SPARKLE_VERSION: "{circleci_yml_version}"\n'
    )
    (cci / "config.yml").write_text(cci_cfg)
    (root / "Package.resolved").write_text(root_resolved)
    wrapper = root / "PathChanger.xcodeproj" / "project.xcworkspace" / "xcshareddata" / "swiftpm"
    wrapper.mkdir(parents=True, exist_ok=True)
    (wrapper / "Package.resolved").write_text(wrapper_resolved)


def expect_pass(name: str, **kwargs) -> None:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_fixture(root, **kwargs)
        try:
            passes = vl.validate(root)
            report(len(passes) == 3, name, f"got {len(passes)} passes")
        except vl.ValidationError as error:
            report(False, name, f"unexpected FAIL: {error}")


def expect_fail(name: str, needle: str, **kwargs) -> None:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        write_fixture(root, **kwargs)
        try:
            vl.validate(root)
            report(False, name, "validator passed but should have failed")
        except vl.ValidationError as error:
            report(needle in str(error), name, f"wrong failure: {error}")


def main() -> int:
    good_root = resolved_doc(2, [sparkle_pin(), other_pin()])
    good_wrapper = resolved_doc(3, [sparkle_pin(), other_pin()])

    # Baseline: identical v2/v3 lockfiles, agreeing pins -> pass.
    expect_pass("baseline v2+v3 lockfiles converge", root_resolved=good_root, wrapper_resolved=good_wrapper)

    # Drift shapes that must fail closed.
    expect_fail(
        "wrapper Sparkle version drift",
        "!= pinned",
        root_resolved=good_root,
        wrapper_resolved=resolved_doc(3, [sparkle_pin(version="2.8.2"), other_pin()]),
    )
    expect_fail(
        "wrapper Sparkle revision drift",
        "revision drift",
        root_resolved=good_root,
        wrapper_resolved=resolved_doc(3, [sparkle_pin(revision=REV_B), other_pin()]),
    )
    expect_fail(
        "pin-set divergence (extra pin in wrapper)",
        "pin sets diverge",
        root_resolved=good_root,
        wrapper_resolved=resolved_doc(3, [sparkle_pin(), other_pin(), {
            "identity": "extra-dep", "kind": "remoteSourceControl",
            "location": "https://example.com/extra", "state": {"revision": "d"*40, "version": "1.0.0"}}]),
    )
    expect_fail(
        "malformed JSON in wrapper lockfile",
        "invalid JSON",
        root_resolved=good_root,
        wrapper_resolved="{not json",
    )
    expect_fail(
        "missing pins array",
        "pins",
        root_resolved=good_root,
        wrapper_resolved='{"version": 3}',
    )
    expect_fail(
        "no Sparkle pin in root lockfile",
        "exactly one Sparkle pin",
        root_resolved=resolved_doc(2, [other_pin()]),
        wrapper_resolved=good_wrapper,
    )
    expect_fail(
        "release.yml SPARKLE_VERSION disagrees",
        "pin drift",
        root_resolved=good_root,
        wrapper_resolved=good_wrapper,
        release_yml_version="2.9.0",
    )
    expect_fail(
        ".circleci/config.yml SPARKLE_VERSION disagrees",
        "pin drift",
        root_resolved=good_root,
        wrapper_resolved=good_wrapper,
        circleci_yml_version="2.9.0",
    )
    expect_fail(
        "project.yml exactVersion disagrees",
        "pin drift",
        root_resolved=good_root,
        wrapper_resolved=good_wrapper,
        project_yml_version="9.9.9",
    )
    expect_fail(
        "project.yml malformed pin rejected",
        "no match",
        root_resolved=good_root,
        wrapper_resolved=good_wrapper,
        project_yml_version="2.8",  # two-component pin does not match the semver extraction
    )

    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
