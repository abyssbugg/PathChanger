#!/usr/bin/env python3
"""Static checks for CI runner labels and the pinned Xcode (CI-1).

Run: python3 scripts/test_ci_runners.py

GitHub retired the macos-14 image on 2026-11-02; every job that asked for it was
cancelled before starting ("The configuration 'macos-14-arm64-us-default' is not
supported"). Every workflow job must use the pinned, supported Apple Silicon label and
every workflow must pin one Xcode through DEVELOPER_DIR, so a runner-image default
change can never silently change the toolchain.
"""

from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNNER = "xcode-27"
DEVELOPER_DIR = "/Applications/Xcode_27.2.app/Contents/Developer"
RETIRED = ("macos-14", "macos-13", "macos-12", "macos-11")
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


def runner_labels(workflow: str) -> list[str]:
    return [m.strip().strip("'\"") for m in re.findall(r"(?m)^\s*runs-on:\s*(\S+)\s*$", workflow)]


def pins_xcode(workflow: str) -> bool:
    env = re.search(r"(?ms)^env:\n((?:^[ \t]+.*\n?)*)", workflow)
    return bool(env) and re.search(rf"(?m)^\s+DEVELOPER_DIR:\s*['\"]?{re.escape(DEVELOPER_DIR)}['\"]?\s*$", env.group(1)) is not None


def workflow_problems(workflow: str) -> list[str]:
    problems = []
    labels = runner_labels(workflow)
    if not labels:
        problems.append("no runs-on")
    for label in labels:
        if label != RUNNER:
            problems.append(f"runs-on {label} (expected {RUNNER})")
        if label in RETIRED or label.endswith("-latest") or "latest" in label:
            problems.append(f"runs-on {label} is retired or floating")
    if not pins_xcode(workflow):
        problems.append(f"workflow env does not pin DEVELOPER_DIR={DEVELOPER_DIR}")
    return problems


def self_tests() -> None:
    good = f"env:\n  DEVELOPER_DIR: {DEVELOPER_DIR}\njobs:\n  a:\n    runs-on: {RUNNER}\n"
    report(workflow_problems(good) == [], "checker accepts the pinned runner and Xcode")
    report(bool(workflow_problems(good.replace(RUNNER, "macos-14"))), "checker rejects the retired macos-14 label")
    report(bool(workflow_problems(good.replace(RUNNER, "macos-latest"))), "checker rejects a floating -latest label")
    report(bool(workflow_problems(good.replace(f"  DEVELOPER_DIR: {DEVELOPER_DIR}\n", ""))), "checker rejects a workflow without the Xcode pin")
    report(bool(workflow_problems(good + "  b:\n    runs-on: macos-15\n")), "checker rejects any second job on another label")


def repository_checks() -> None:
    workflows = sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / ".github/workflows").glob("*.yaml")])
    report(len(workflows) >= 3, "the release, release-validation and bump workflows are present", str([w.name for w in workflows]))
    allowed = {"release.yml", "release-validation.yml", "pymobiledevice3-bump.yml"}
    extra = sorted(w.name for w in workflows if w.name not in allowed)
    report(not extra, "GitHub Actions runs no development CI: CircleCI is the only CI (owner decision 2026-12-15)", str(extra))
    for path in workflows:
        if path.name not in allowed:
            continue
        on = re.search(r"(?ms)^on:\n((?:^[ \t]+.*\n?)*)", path.read_text(encoding="utf-8"))
        triggers = re.findall(r"(?m)^  ([a-z_]+):", on.group(1)) if on else []
        dev = sorted(set(triggers) & {"push", "pull_request", "pull_request_target", "merge_group"})
        report(bool(on) and not dev, f"{path.name} never runs on pushes or pull requests", str(dev or triggers))
    for path in workflows:
        problems = workflow_problems(path.read_text(encoding="utf-8"))
        report(not problems, f"{path.name} uses {RUNNER} and pins Xcode 27.2", "; ".join(problems))
    doc = (ROOT / "docs/test-gates.md").read_text(encoding="utf-8")
    report("macos-14" not in doc, "docs/test-gates.md no longer names macos-14")
    report(RUNNER in doc and "Xcode 27.2" in doc, "docs/test-gates.md names the runner and Xcode 27.2")


def a1_checks() -> None:
    """A1 (owner decision 2026-12-05): SwiftPM jobs only build; the app-hosted scheme gate runs
    the tests. `swift test` runs outside the app (Bundle.main is the xctest tool), so 49
    resource/localization tests can only fail there."""
    strip = lambda text: "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
    cci = strip((ROOT / ".circleci/config.yml").read_text(encoding="utf-8"))
    job = re.search(r"(?ms)^  build-test:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|^workflows:|\Z)", cci)
    report(bool(job) and "swift test" not in job.group(1), "CircleCI build-test job does not run swift test")
    report(bool(job) and "swift build -c debug" in job.group(1) and "swift build -c release" in job.group(1),
           "CircleCI build-test job builds Debug and Release")
    report("xcodebuild test" in cci, "CircleCI runs the app-hosted scheme gate")
    report(re.search(r"(?m)^\s+xcode: 27\.2\.0$", cci) is not None, "CircleCI pins Xcode 27.2")
    workflow = re.search(r"(?ms)^workflows:\n(.*)", cci)
    for name in ("config-validation", "security-scan", "lint", "build-test", "scheme-gate"):
        report(bool(workflow) and re.search(rf"(?m)^\s+- {name}$", workflow.group(1)) is not None,
               f"CircleCI runs the required {name} job")


def main() -> int:
    for section in (self_tests, repository_checks, a1_checks):
        try:
            section()
        except Exception as error:  # a crash is a failure, never a skip
            report(False, f"section crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
