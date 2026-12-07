#!/usr/bin/env python3
"""Static checks: both release workflows verify the bundled localizations (AUD2-1, CI side).

Run: python3 scripts/test_ci_release_localizations.py

The app reads every string from its own bundle. A release bundle without
Contents/Resources/{en,ja}.lproj/Localizable.strings shows raw keys. Each release
workflow must, after the signed bundle is built and before the DMG is made, fail
closed unless both tables exist, pass plutil -lint, and resolve a known string
(settings.title: en "Settings", ja "設定").
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEP = "Verify App Bundle Localizations"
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


def step_block(workflow: str, name: str) -> str:
    m = re.search(rf"(?ms)^    - name: {re.escape(name)}\n(.*?)(?=^    - name: |\Z)", workflow)
    return m.group(1) if m else ""


def problems(workflow: str) -> list[str]:
    found = []
    block = step_block(workflow, STEP)
    if not block:
        return [f"no '{STEP}' step"]
    order = [workflow.find(f"- name: {n}") for n in ("Create Signed App Bundle", STEP, "Create DMG")]
    if not (0 <= order[0] < order[1] < order[2]):
        found.append("step is not between 'Create Signed App Bundle' and 'Create DMG'")
    if "set -euo pipefail" not in block:
        found.append("step is not fail-closed (set -euo pipefail)")
    if "|| true" in block or "continue-on-error" in block:
        found.append("step hides a failure")
    for lang in ("en", "ja"):
        if f"{lang}.lproj/Localizable.strings" not in block.replace("${lang}", lang) and "for lang in en ja" not in block:
            found.append(f"{lang} table not checked")
    if "plutil -lint" not in block:
        found.append("tables are not linted")
    if "settings.title" not in block or "設定" not in block or "Settings" not in block:
        found.append("no known en/ja string is resolved")
    return found


def self_tests() -> None:
    good = (
        "    - name: Create Signed App Bundle\n      run: x\n"
        f"    - name: {STEP}\n      run: |\n        set -euo pipefail\n        for lang in en ja; do\n"
        "          f=\"$APP/Contents/Resources/${lang}.lproj/Localizable.strings\"\n          plutil -lint \"$f\"\n        done\n"
        "        # settings.title en Settings ja 設定\n"
        "    - name: Create DMG\n      run: y\n"
    )
    report(problems(good) == [], "checker accepts a complete step", "; ".join(problems(good)))
    report(bool(problems(good.replace(f"- name: {STEP}", "- name: Something Else"))), "checker rejects a missing step")
    report(bool(problems(good.replace("plutil -lint", "true"))), "checker rejects a step without lint")
    report(bool(problems(good.replace("set -euo pipefail", ""))), "checker rejects a step that is not fail-closed")
    report(bool(problems(good.replace("設定", "x"))), "checker rejects a step that resolves no ja string")


def repository_checks() -> None:
    for name in ("release.yml", "release-validation.yml"):
        text = (ROOT / ".github/workflows" / name).read_text(encoding="utf-8")
        found = problems(text)
        report(not found, f"{name} verifies the bundled en and ja localizations", "; ".join(found))


def main() -> int:
    for section in (self_tests, repository_checks):
        try:
            section()
        except Exception as error:  # a crash is a failure, never a skip
            report(False, f"section crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
