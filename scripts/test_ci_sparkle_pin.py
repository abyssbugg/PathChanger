#!/usr/bin/env python3
"""Static checks: Sparkle is pinned to a release without the known advisories (SEC-1).

Run: python3 scripts/test_ci_sparkle_pin.py

Sparkle <= 2.9.1 is affected by GHSA-g3hp-f6mg-559v (AppInstaller XPC listener accepts
unvalidated connections) and GHSA-hg88-v3cw-3qrh (binary-delta symlink traversal); both are
fixed in 2.9.2. Every pin (Package.swift, both Package.resolved files, project.yml, both
release workflows) must name the same version, at least 2.9.2, and the release workflows
must carry the official tarball's SHA-256 for that version.
"""

from __future__ import annotations

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIRST_PATCHED = (2, 9, 2)
PASS_COUNT = 0
FAIL_COUNT = 0


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL {name}{': ' + detail if detail else ''}")


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def pins() -> dict[str, str]:
    found = {}
    m = re.search(r'sparkle-project/Sparkle",\s*exact:\s*"([0-9.]+)"', read("Package.swift"))
    found["Package.swift"] = m.group(1) if m else ""
    for rel in ("Package.resolved", "PathChanger.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"):
        data = json.loads(read(rel))
        found[rel] = next((p["state"]["version"] for p in data["pins"] if p["identity"] == "sparkle"), "")
    m = re.search(r"(?m)^\s*exactVersion:\s*([0-9.]+)\s*$", read("project.yml"))
    found["project.yml"] = m.group(1) if m else ""
    for wf in ("release.yml", "release-validation.yml"):
        m = re.search(r'(?m)^\s*SPARKLE_VERSION:\s*"([0-9.]+)"', read(f".github/workflows/{wf}"))
        found[wf] = m.group(1) if m else ""
    return found


def main() -> int:
    try:
        found = pins()
        versions = set(found.values())
        report(len(versions) == 1 and "" not in versions, "every Sparkle pin names the same version", str(found))
        version = next(iter(versions)) if len(versions) == 1 else "0"
        parsed = tuple(int(x) for x in version.split(".")) if version.replace(".", "").isdigit() else (0,)
        report(parsed >= FIRST_PATCHED, f"Sparkle {version} is at least {'.'.join(map(str, FIRST_PATCHED))} (advisories fixed)")
        for wf in ("release.yml", "release-validation.yml"):
            text = read(f".github/workflows/{wf}")
            sha = re.search(r'(?m)^\s*SPARKLE_SHA256:\s*"([0-9a-f]{64})"', text)
            report(bool(sha) and sha.group(1) != "5cddb7695674ef7704268f38eccaee80e3accbf19e61c1689efff5b6116d85be",
                   f"{wf} carries a tarball SHA-256 for the new version (not the 2.8.1 one)")
    except Exception as error:  # a crash is a failure, never a skip
        report(False, f"crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
