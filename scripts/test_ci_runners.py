#!/usr/bin/env python3
"""Static checks for CI runner labels and the pinned Xcode (CI-1).

Run: python3 scripts/test_ci_runners.py

GitHub retired the macos-14 image on 2026-11-02; every job that asked for it was
cancelled before starting ("The configuration 'macos-14-arm64-us-default' is not
supported"). Every workflow job must use its pinned, supported Apple Silicon label; release workflows
must pin one Xcode through DEVELOPER_DIR, while Python maintenance workflows stay on
standard Apple Silicon runners without referencing unavailable Xcode paths.
"""

from __future__ import annotations

import importlib.util
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNNER = "macos-26"
PYTHON_RUNNER = "macos-26"
DEVELOPER_DIR = "/Applications/Xcode_26.6.app/Contents/Developer"
RETIRED = ("macos-14", "macos-13", "macos-12", "macos-11")
UNAVAILABLE_GH = ("xcode-27",)
RELEASE_WORKFLOWS = {"release.yml", "release-validation.yml"}
PYTHON_MAINTENANCE_WORKFLOWS = {"pymobiledevice3-bump.yml", "python-compatibility-probe.yml"}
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


def workflow_problems(
    workflow: str,
    expected_runner: str = RUNNER,
    require_xcode: bool = True,
) -> list[str]:
    problems = []
    labels = runner_labels(workflow)
    if not labels:
        problems.append("no runs-on")
    for label in labels:
        if label != expected_runner:
            problems.append(f"runs-on {label} (expected {expected_runner})")
        if label in RETIRED or label in UNAVAILABLE_GH or label.endswith("-latest") or "latest" in label:
            problems.append(f"runs-on {label} is retired, unavailable, or floating")
    if require_xcode and not pins_xcode(workflow):
        problems.append(f"workflow env does not pin DEVELOPER_DIR={DEVELOPER_DIR}")
    if not require_xcode:
        active = _strip_comment_lines(workflow)
        if "Xcode_27" in active or "Xcode_26" in active:
            problems.append("Python maintenance workflow must not reference pinned Xcode path")
        if re.search(r"(?m)^\s*DEVELOPER_DIR:", active):
            problems.append("Python maintenance workflow must not pin DEVELOPER_DIR")
    return problems


def self_tests() -> None:
    good = f"env:\n  DEVELOPER_DIR: {DEVELOPER_DIR}\njobs:\n  a:\n    runs-on: {RUNNER}\n"
    report(workflow_problems(good) == [], "checker accepts the pinned runner and Xcode")
    report(bool(workflow_problems(good.replace(RUNNER, "macos-14"))), "checker rejects the retired macos-14 label")
    report(bool(workflow_problems(good.replace(RUNNER, "xcode-27"))), "checker rejects the unavailable xcode-27 label")
    report(bool(workflow_problems(good.replace(RUNNER, "macos-latest"))), "checker rejects a floating -latest label")
    report(bool(workflow_problems(good.replace(f"  DEVELOPER_DIR: {DEVELOPER_DIR}\n", ""))), "checker rejects a workflow without the Xcode pin")
    report(bool(workflow_problems(good + "  b:\n    runs-on: macos-15\n")), "checker rejects any second job on another label")
    py_good = f"# Note: Xcode 26.6 is only for release workflows.\njobs:\n  a:\n    runs-on: {PYTHON_RUNNER}\n"
    report(workflow_problems(py_good, expected_runner=PYTHON_RUNNER, require_xcode=False) == [],
           "checker accepts standard Apple Silicon macos-26 runner for Python maintenance workflows")
    report(bool(workflow_problems(py_good.replace(PYTHON_RUNNER, "xcode-27"), expected_runner=PYTHON_RUNNER, require_xcode=False)),
           "checker rejects unavailable xcode-27 on Python maintenance workflows")
    report(bool(workflow_problems(f"env:\n  DEVELOPER_DIR: {DEVELOPER_DIR}\n" + py_good,
                                  expected_runner=PYTHON_RUNNER, require_xcode=False)),
           "checker rejects active DEVELOPER_DIR on Python maintenance workflows")
    report(bool(workflow_problems("env:\n  DEVELOPER_DIR: /Applications/Xcode_27.2.app/Contents/Developer\n" + py_good,
                                  expected_runner=PYTHON_RUNNER, require_xcode=False)),
           "checker rejects unavailable Xcode_27 path on Python maintenance workflows")


def repository_checks() -> None:
    workflows = sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / ".github/workflows").glob("*.yaml")])
    report(len(workflows) >= 4, "the release, release-validation, bump and python-probe workflows are present", str([w.name for w in workflows]))
    allowed = RELEASE_WORKFLOWS | PYTHON_MAINTENANCE_WORKFLOWS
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
        if path.name in PYTHON_MAINTENANCE_WORKFLOWS:
            problems = workflow_problems(path.read_text(encoding="utf-8"), expected_runner=PYTHON_RUNNER, require_xcode=False)
            report(not problems, f"{path.name} uses standard Apple Silicon runner {PYTHON_RUNNER}", "; ".join(problems))
        else:
            problems = workflow_problems(path.read_text(encoding="utf-8"))
            report(not problems, f"{path.name} uses {RUNNER} and pins Xcode 26.6", "; ".join(problems))
    doc = (ROOT / "docs/test-gates.md").read_text(encoding="utf-8")
    report("macos-14" not in doc, "docs/test-gates.md no longer names macos-14")
    report(RUNNER in doc and "Xcode 26.6" in doc and "Xcode 27.2" in doc,
           "docs/test-gates.md names the GitHub macos-26 / Xcode 26.6 release runner and CircleCI Xcode 27.2")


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


def _strip_comment_lines(text: str) -> str:
    """Drop whole-line '#' comments so static checks match active lines only."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def _parse_uv_lock_entries(lock_text: str) -> list[tuple[str, list[str], bool]]:
    """Parse non-comment pip requirements, their --hash=sha256 digests, and token validity."""
    joined = re.sub(r"\\[ \t]*\n[ \t]*", " ", _strip_comment_lines(lock_text))
    entries: list[tuple[str, list[str], bool]] = []
    for raw in joined.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        tokens = line.split()
        spec = tokens[0]
        trailing = tokens[1:]
        only_sha256_flags = all(token.startswith("--hash=sha256:") for token in trailing)
        hashes = [token.removeprefix("--hash=sha256:") for token in trailing if token.startswith("--hash=sha256:")]
        entries.append((spec, hashes, only_sha256_flags))
    return entries


def tool_pin_checks() -> None:
    """BL-033: CI tool installs are version- and checksum-pinned, never floating."""
    uv_lock_path = ROOT / "scripts/requirements-uv.lock"
    report(uv_lock_path.exists(), "scripts/requirements-uv.lock exists for uv hash pinning")
    if uv_lock_path.exists():
        entries = _parse_uv_lock_entries(uv_lock_path.read_text(encoding="utf-8"))
        arm64_sha = "2a9ff188b442419c7aadebc445fcc1f287b25f99af50fa6d563b90cc0047b7cf"
        valid_hashes = len(entries) == 1 and entries[0][2] and bool(entries[0][1]) and all(
            re.fullmatch(r"[0-9a-f]{64}", digest) for digest in entries[0][1]
        )
        report(len(entries) == 1 and entries[0][0] == "uv==0.13.10" and valid_hashes,
               "scripts/requirements-uv.lock parses solely as uv==0.13.10 with valid SHA-256 hashes")
        report(len(entries) == 1 and arm64_sha in entries[0][1],
               "scripts/requirements-uv.lock includes the macOS arm64 wheel SHA-256 on uv==0.13.10")
    for wf_name in ("pymobiledevice3-bump.yml", "python-compatibility-probe.yml"):
        wf_raw = (ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8")
        wf = re.sub(r"\\[ \t]*\n[ \t]*", " ", _strip_comment_lines(wf_raw))
        uv_line = next(
            (line for line in wf.splitlines() if "pip install" in line and "-r scripts/requirements-uv.lock" in line),
            "",
        )
        report(
            bool(uv_line)
            and "--require-hashes" in uv_line
            and "--only-binary :all:" in uv_line
            and "--isolated" in uv_line,
            f"{wf_name} installs uv with --isolated --require-hashes --only-binary :all:",
            uv_line,
        )
        direct_uv = any(
            "pip install" in line and re.search(r"""(?<![\w.-])uv(?=\s|$|[<>=!~'"])""", line)
            for line in wf.splitlines()
        )
        report(not direct_uv, f"{wf_name} never runs a direct pip install of uv (single- or multi-line)")

    cci = _strip_comment_lines((ROOT / ".circleci/config.yml").read_text(encoding="utf-8"))
    lint_job = re.search(r"(?ms)^  lint:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|^workflows:|\Z)", cci)
    lint_text = lint_job.group(1) if lint_job else ""
    report("brew install swiftlint" not in lint_text,
           "CircleCI lint job does not run unpinned brew install swiftlint")
    install_start = lint_text.find("name: Install SwiftLint")
    run_start = lint_text.find("name: Run SwiftLint")
    install_step = lint_text[install_start:run_start] if 0 <= install_start < run_start else ""
    expected_sha = "c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0"
    report('SWIFTLINT_VERSION="0.65.1"' in install_step and "portable_swiftlint.zip" in install_step,
           "CircleCI lint install step downloads pinned portable_swiftlint.zip 0.65.1")
    verify_pos = install_step.find("shasum -a 256 -c -")
    unzip_match = re.search(r"\bunzip\b", install_step)
    report(
        f'SWIFTLINT_SHA256="{expected_sha}"' in install_step
        and "set -euo pipefail" in install_step
        and verify_pos != -1
        and unzip_match is not None
        and unzip_match.start() > verify_pos,
        "CircleCI SwiftLint install enforces set -euo pipefail and verifies the exact SHA-256 before unzip",
    )


def markdown_links_checks() -> None:
    """BL-037: check-markdown-links.py skips docs/archive/ and semantic-review/ paths cleanly."""
    script_path = ROOT / "scripts/check-markdown-links.py"
    spec = importlib.util.spec_from_file_location("check_markdown_links", script_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    report(not module.should_check_file(Path("docs/archive/AGENT_LOG.md")),
           "check-markdown-links skips relative docs/archive/ files")
    report(not module.should_check_file(Path("/repo/docs/archive/2026-08-audit/report.md")),
           "check-markdown-links skips absolute docs/archive/ paths")
    report(not module.should_check_file(Path("semantic-review/2026-11-02-review.md")),
           "check-markdown-links skips semantic-review/ files")
    report(module.should_check_file(Path("docs/test-gates.md")),
           "check-markdown-links checks active docs/ files")
    report(module.should_check_file(Path("README.md")),
           "check-markdown-links checks root README.md")


def circleci_release_validation_checks() -> None:
    """Hybrid release validation: CircleCI provides an opt-in macOS release-validation
    workflow (default off) with the same signing/notarization/Sparkle security invariants
    as .github/workflows/release-validation.yml."""
    cci = _strip_comment_lines((ROOT / ".circleci/config.yml").read_text(encoding="utf-8"))
    report(
        re.search(r"(?ms)^parameters:\n.*?^\s+run_release_validation:\n\s+type:\s*boolean\n\s+default:\s*false$", cci)
        is not None,
        "CircleCI config declares run_release_validation boolean parameter defaulting to false",
    )
    report(
        re.search(r"(?ms)^parameters:\n.*?^\s+release_tag:\n\s+type:\s*string\n\s+default:\s*\"v1\.0\.0\"$", cci)
        is not None,
        "CircleCI config declares release_tag string parameter",
    )
    job_match = re.search(r"(?ms)^  release-validation:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|^workflows:|\Z)", cci)
    report(bool(job_match), "CircleCI config defines an opt-in release-validation job")
    if not job_match:
        return
    job = job_match.group(1)
    mac_exec = re.search(r"(?ms)^executors:\n.*?^  mac:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|^[a-z]+:|\Z)", cci)
    report(
        re.search(r"(?m)^    executor: mac$", job) is not None
        and bool(mac_exec)
        and re.search(r"(?m)^\s+xcode:\s*27\.2\.0$", mac_exec.group(1)) is not None,
        "CircleCI release-validation runs on the mac executor pinned to Xcode 27.2.0",
    )
    report('SPARKLE_VERSION: "2.10.1"' in job,
           "CircleCI release-validation pins SPARKLE_VERSION 2.10.1")
    report('SPARKLE_SHA256: "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"' in job,
           "CircleCI release-validation pins Sparkle 2.10.1 SHA-256")
    sparkle_step = re.search(r"(?ms)name: Setup Sparkle\n(.*?)(?=^      - run:|\Z)", job)
    sparkle_text = sparkle_step.group(1) if sparkle_step else ""
    verify_pos = sparkle_text.find("shasum -a 256 -c -")
    tar_pos = sparkle_text.find("tar -xf sparkle.tar.xz")
    report(
        "set -euo pipefail" in sparkle_text
        and "|| true" not in sparkle_text
        and "|| :" not in sparkle_text
        and re.search(r"shasum -a 256 -c -\s*\|\|", sparkle_text) is None
        and 0 <= verify_pos < tar_pos,
        "CircleCI release-validation enforces fatal Sparkle SHA-256 verification before tar extraction",
    )
    report("restore-spm" not in job and "save-spm" not in job,
           "CircleCI release-validation never restores or saves the shared feature-branch SPM cache")
    report("REQUIRE_PRODUCTION_SIGNING=1" in job and "./build-app-bundle.sh" in job,
           "CircleCI release-validation enforces REQUIRE_PRODUCTION_SIGNING=1 on build-app-bundle.sh")
    report("umask 077" in job and "mktemp" in job,
           "CircleCI release-validation creates secret temp files via mktemp under umask 077")
    report("security import" in job and " -A" not in job,
           "CircleCI release-validation never passes -A (any-application ACL) to security import")
    keychain_export = job.find("export SIGNING_KEYCHAIN_PATH=")
    keychain_create = job.find("security create-keychain")
    report(0 <= keychain_export < keychain_create,
           "CircleCI release-validation exports SIGNING_KEYCHAIN_PATH before creating the keychain")
    notary_ok = (
        "store-notary-credentials.py" in job
        and "--password-stdin" in job
        and "env -u APPLE_APP_SPECIFIC_PASSWORD" in job
    )
    report(notary_ok,
           "CircleCI release-validation passes notary password via stdin with env -u (never argv)")
    report(re.search(r"--password(?:\s|=)", job) is None,
           "CircleCI release-validation never passes --password on the command line")
    report("lipo -archs" in job and "requirements-location.lock" in job,
           "CircleCI release-validation checks arm64 architecture and bundled requirements-location.lock")
    report("en.lproj/Localizable.strings" in job or "for lang in en ja" in job,
           "CircleCI release-validation verifies bundled en/ja localizations")
    dmg_sign_pos = job.find('codesign --force --sign "$MACOS_DEVELOPER_ID_APPLICATION"')
    dmg_verify_pos = job.find('codesign --verify --strict --verbose=2 "$DMG_PATH"')
    notary_pos = job.find("xcrun notarytool submit")
    report(0 <= dmg_sign_pos < dmg_verify_pos < notary_pos,
           "CircleCI release-validation signs and verifies the DMG before notarization")
    report("Print :SUPublicEDKey" in job and "isValidSignature(sig, for: payload)" in job,
           "CircleCI release-validation verifies the Sparkle signature against bundled SUPublicEDKey")
    xattr_suppressed = (
        'xattr -lr "$APP" 2>/dev/null' in job
        or 'xattr -l "$DMG_PATH" 2>/dev/null' in job
        or 'xattr -lr "$APP_IN_DMG" 2>/dev/null' in job
    )
    report(not xattr_suppressed,
           "CircleCI release-validation does not swallow xattr scan errors")
    report("spctl --assess" in job and "xcrun stapler validate" in job,
           "CircleCI release-validation checks Gatekeeper assessment and stapling")
    report(re.search(r"(?m)^\s+trap .*hdiutil detach -force.*$", job) is not None,
           "CircleCI release-validation falls back to hdiutil detach -force in trap")
    report("when: always" in job and "security delete-keychain" in job,
           "CircleCI release-validation deletes the ephemeral signing keychain with when: always")
    report("gh release" not in job and "git push" not in job,
           "CircleCI release-validation is strictly non-publishing (no gh release or git push)")
    wf_match = re.search(r"(?ms)^workflows:\n(.*)", cci)
    wf = wf_match.group(1) if wf_match else ""
    validate_wf = re.search(r"(?ms)^  validate:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", wf)
    report(
        bool(validate_wf)
        and re.search(r"(?ms)^\s+when:\n\s+not:\s*<<\s*pipeline\.parameters\.run_release_validation\s*>>",
                      validate_wf.group(1)) is not None
        and "pathchanger-release-signing" not in validate_wf.group(1),
        "CircleCI validate workflow runs by default and never attaches the release-signing context",
    )
    release_wf = re.search(r"(?ms)^  release-validation:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", wf)
    release_wf_body = release_wf.group(1) if release_wf else ""
    report(
        bool(release_wf)
        and re.search(
            r"(?ms)^\s+when:\s*<<\s*pipeline\.parameters\.run_release_validation\s*>>\n"
            r"\s+jobs:\n\s+- release-validation:\n"
            r"\s+context:\s*pathchanger-release-signing\n"
            r"\s+filters:\n\s+branches:\n\s+only:\s*main$",
            release_wf_body,
        ) is not None,
        "CircleCI release-validation workflow is opt-in, main-only, and scoped to pathchanger-release-signing context",
    )


def main() -> int:
    for section in (
        self_tests,
        repository_checks,
        a1_checks,
        tool_pin_checks,
        markdown_links_checks,
        circleci_release_validation_checks,
    ):
        try:
            section()
        except Exception as error:  # a crash is a failure, never a skip
            report(False, f"section crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
