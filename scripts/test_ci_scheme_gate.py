#!/usr/bin/env python3
"""Static checks for the CI scheme gate (P1-4).

Run: python3 scripts/test_ci_scheme_gate.py

CI must run the Xcode scheme's test action under ReleaseTesting (the configuration the
local FlowDeck gate runs), ad-hoc signed, with device, privileged and managed-runtime
tests off, on the committed PathChanger.xcodeproj (never a silently regenerated one).
"""

from __future__ import annotations

import re
import shlex
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PASS_COUNT = 0
FAIL_COUNT = 0
OPT_INS = ("PATHCHANGER_RUN_DEVICE_TESTS", "PATHCHANGER_RUN_PRIVILEGED_TESTS", "PATHCHANGER_MANAGED_RUNTIME_PRESENT")


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL {name}{': ' + detail if detail else ''}")


def job_block(workflow: str, job: str) -> str:
    """Text of one job under `jobs:` (from `  <job>:` to the next two-space key)."""
    match = re.search(rf"(?ms)^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", workflow)
    return match.group(1) if match else ""


def scheme_gate_checks(workflow: str, scheme: str, project: str) -> None:
    job = job_block(workflow, "scheme-gate")
    report(bool(job), "the CircleCI config has a scheme-gate job")
    if not job:
        return
    report("name: Test Scheme (ReleaseTesting)" in job, "the step is named Test Scheme (ReleaseTesting)")
    report(re.search(r"(?m)^    executor: mac$", job) is not None, "the job runs on the mac executor")
    executor = job_block(workflow.split("\njobs:\n")[0], "mac")
    report(re.search(r"(?m)^\s+xcode: 27\.2\.0$", executor) is not None, "the mac executor pins Xcode 27.2 (Apple Silicon)")
    report(re.search(r"(?m)^\s*if:", job) is None, "the job is never skipped by a condition")
    report("continue-on-error" not in job and "|| true" not in job, "the job never hides a failure")
    active_job = "\n".join(line for line in job.splitlines() if not line.lstrip().startswith("#"))
    build = re.search(r"xcodebuild test\b(?:[^\n]*\\\n)*[^\n]*", active_job)
    command = build.group(0) if build else ""
    report(bool(command), "the job runs xcodebuild test")
    for part in ("-project PathChanger.xcodeproj", "-scheme PathChanger", "-configuration ReleaseTesting",
                 "-destination 'platform=macOS,arch=arm64'", "CODE_SIGN_IDENTITY=-"):
        report(part in command, f"xcodebuild test uses {part}", command[:200])
    try:
        lexer = shlex.shlex(re.sub(r"\\[ \t]*\n[ \t]*", " ", command), posix=True, punctuation_chars="|;&")
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        tokens = []
    cmd_tokens: list[str] = []
    for token in tokens:
        if token in ("|", "||", ";", "&", "&&"):
            break
        cmd_tokens.append(token)
    pairs = list(zip(cmd_tokens, cmd_tokens[1:]))
    report(("-test-timeouts-enabled", "YES") in pairs,
           "xcodebuild test uses exact -test-timeouts-enabled YES", command[:200])
    report(("-default-test-execution-time-allowance", "120") in pairs,
           "xcodebuild test uses exact -default-test-execution-time-allowance 120", command[:200])
    configurations = re.findall(r"-configuration\s+(\S+)", job)
    report(configurations == ["ReleaseTesting"], "ReleaseTesting is the only configuration in the job", str(configurations))
    for name in OPT_INS:
        for key in (name, f"TEST_RUNNER_{name}"):
            report(re.search(rf'(?m)^\s*{key}: "0"$', executor) is not None, f"the job's executor sets {key} to 0")
    report("xcodegen" not in job, "the job builds the committed project, never a regenerated one")
    wrapper = job.find("python3 scripts/validate-xcode-wrapper.py")
    report(0 <= wrapper < job.find("xcodebuild test"), "wrapper parity is checked before the scheme is built")
    report("Executed" in job and "skipped" in job.lower(), "the job prints the executed and skipped counts")
    for name in OPT_INS:
        report(re.search(rf'{name}: "?1"?', workflow) is None, f"the CircleCI config never turns on {name}")
    test_action = re.search(r"<TestAction\s+buildConfiguration = \"([^\"]+)\"", scheme)
    report(bool(test_action) and test_action.group(1) == "ReleaseTesting", "the scheme's test action uses ReleaseTesting")
    report(re.search(r"(?m)^    test:\n      config: ReleaseTesting$", project) is not None,
           "project.yml generates the test action with ReleaseTesting")
    report(not any(name in scheme or name in project for name in OPT_INS),
           "the scheme and project.yml never set a test opt-in")


def docs_checks(doc: str, contributing: str) -> None:
    report(bool(doc), "docs/test-gates.md exists")
    for phrase in ("Build (Debug)", "Scheme Gate (ReleaseTesting)", "local FlowDeck gate",
                   "PATHCHANGER_MANAGED_RUNTIME_PRESENT", "No gate here is a device test"):
        report(phrase in doc, f"docs/test-gates.md explains {phrase}")
    report("docs/test-gates.md" in contributing, "CONTRIBUTING.md links docs/test-gates.md")


def main() -> int:
    read = lambda rel: (ROOT / rel).read_text(encoding="utf-8") if (ROOT / rel).exists() else ""
    for section in (
        lambda: scheme_gate_checks(read(".circleci/config.yml"),
                                   read("PathChanger.xcodeproj/xcshareddata/xcschemes/PathChanger.xcscheme"),
                                   read("project.yml")),
        lambda: docs_checks(read("docs/test-gates.md"), read("CONTRIBUTING.md")),
    ):
        try:
            section()
        except Exception as error:  # a crash is a failure, never a skip
            report(False, f"section crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
