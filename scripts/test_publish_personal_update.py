#!/usr/bin/env python3
"""Static and behavioral contract tests for scripts/publish-personal-update.sh.

Run: python3 scripts/test_publish_personal_update.py

Verifies that the owner-only personal Sparkle update publisher:
  * Passes bash -n syntax check and enables set -euo pipefail.
  * Fails closed when REQUIRE_PRODUCTION_SIGNING is set to any non-0 value.
  * Accepts only a single unambiguous Apple Development signing identity (rejecting
    empty, bare prefix, ad-hoc "-", Developer ID, spoofed CN, newline/CR, missing,
    or ambiguous identities) and passes targets safely via ENVIRON.
  * Pins the same Sparkle version and SHA-256 as release.yml and verifies the checksum
    before extracting Sparkle tools without bypassing failure.
  * Captures codesign/xattr outputs fail-closed (no SIGPIPE grep -q on codesign -dv,
    no inverted grep -vq, no fail-open `if xattr ... | grep`).
  * Verifies arm64, @rpath/Sparkle.framework, hardened runtime, Apple Development
    authority, 10-char TeamIdentifier, en/ja localization resolution, and CryptoKit
    Ed25519 signature verification against bundled SUPublicEDKey.
  * Uses vX.Y.Z-personal.B tags that release.yml explicitly skips, never clobbers
    existing releases, passes --target to gh release create, and exits before gh
    release create under --dry-run.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "publish-personal-update.sh"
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


def strip_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def check_static_contract() -> None:
    report(SCRIPT.is_file(), "scripts/publish-personal-update.sh exists")
    if not SCRIPT.is_file():
        return

    mode = SCRIPT.stat().st_mode
    report(bool(mode & stat.S_IXUSR), "scripts/publish-personal-update.sh is executable")

    syntax = subprocess.run(  # nosec B603
        ["/bin/bash", "-n", str(SCRIPT)],
        capture_output=True,
        text=True,
        timeout=10,
    )
    report(syntax.returncode == 0, "scripts/publish-personal-update.sh passes bash -n", syntax.stderr.strip())

    raw = SCRIPT.read_text(encoding="utf-8")
    code = strip_comments(raw)

    report("set -euo pipefail" in code, "enables set -euo pipefail")
    report(
        "REQUIRE_PRODUCTION_SIGNING" in code,
        "explicitly checks and refuses non-zero REQUIRE_PRODUCTION_SIGNING",
    )

    # Sparkle version and SHA-256 must match release.yml exactly.
    release_yml = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
    rel_ver = re.search(r'(?m)^\s*SPARKLE_VERSION:\s*"([^"]+)"', release_yml)
    rel_sha = re.search(r'(?m)^\s*SPARKLE_SHA256:\s*"([0-9a-f]{64})"', release_yml)
    scr_ver = re.search(r'(?m)^SPARKLE_VERSION="([^"]+)"', code)
    scr_sha = re.search(r'(?m)^SPARKLE_SHA256="([0-9a-f]{64})"', code)
    report(
        bool(rel_ver and scr_ver and rel_ver.group(1) == scr_ver.group(1)),
        "SPARKLE_VERSION matches release.yml",
        f"script={scr_ver.group(1) if scr_ver else None} release={rel_ver.group(1) if rel_ver else None}",
    )
    report(
        bool(rel_sha and scr_sha and rel_sha.group(1) == scr_sha.group(1)),
        "SPARKLE_SHA256 matches release.yml",
    )

    verify_pos = code.find("shasum -a 256 -c -")
    tar_pos = code.find("tar -xf")
    report(
        0 <= verify_pos < tar_pos
        and re.search(r"shasum -a 256 -c -\s*\|\|", code) is None,
        "verifies Sparkle tarball SHA-256 fail-closed before tar extraction",
    )
    report(
        "./scripts/validate-release-config.sh" in code
        and "./scripts/validate-w1-convergence-lock.sh" in code
        and "python3 scripts/validate-xcode-wrapper.py" in code,
        "runs all three release configuration and wrapper validators directly",
    )
    report(
        "scripts/check_sparkle_build.py" in code,
        "checks CFBundleVersion monotonicity through scripts/check_sparkle_build.py",
    )
    report(
        "scripts/gen_appcast.py" in code,
        "generates appcast.xml through scripts/gen_appcast.py",
    )
    report(
        "isValidSignature(sig, for: payload)" in code and "Print :SUPublicEDKey" in code,
        "verifies Sparkle Ed25519 signature against bundled SUPublicEDKey with CryptoKit",
    )
    report(
        "lipo -archs" in code
        and "requirements-location.lock" in code
        and "otool -L" in code
        and "@rpath/Sparkle.framework" in code,
        "verifies arm64 architecture, Sparkle rpath, and bundled requirements-location.lock",
    )
    report(
        '"Settings"' in code and '"設定"' in code,
        "verifies en/ja localization key resolution (Settings / 設定)",
    )
    report(
        "grep -vq" not in code
        and re.search(r"codesign\s+-dv[^\n]*\|\s*grep\s+-q", code) is None
        and "CODESIGN_INFO=" in code
        and "Authority=Apple Development:" in code
        and "^TeamIdentifier=[A-Z0-9]{10}$" in code
        and "^CodeDirectory .*runtime" in code,
        "captures codesign -dv fail-closed without SIGPIPE grep -q or inverted grep -vq",
    )
    report(
        re.search(r"(?m)^\s*if\s+xattr\b", code) is None
        and 'APP_XATTRS="$(xattr -lr "$APP")"' in code
        and 'DMG_XATTRS="$(xattr -l "$DMG_PATH")"' in code
        and "xattr -lr \"$APP\" 2>/dev/null" not in code
        and "xattr -l \"$DMG_PATH\" 2>/dev/null" not in code,
        "captures xattr output outside if statements (fail-closed, never swallowing errors)",
    )
    report(
        "un-notarized" in raw.lower() or "not notarized" in raw.lower(),
        "release notes clearly state the personal build is not Apple-notarized",
    )
    joined = re.sub(r"\\[ \t]*\n[ \t]*", " ", code)
    build_lines = [line for line in joined.splitlines() if "build-app-bundle.sh" in line]
    report(
        bool(build_lines)
        and all("REQUIRE_PRODUCTION_SIGNING=1" not in line for line in build_lines)
        and all("env -u SIGNING_KEYCHAIN_PATH" in line for line in build_lines)
        and not re.search(r"(?m)^\s*(?:export\s+)?REQUIRE_PRODUCTION_SIGNING=1\b", code),
        "never sets REQUIRE_PRODUCTION_SIGNING=1 and clears SIGNING_KEYCHAIN_PATH for build-app-bundle.sh",
    )

    dry_run_pos = code.find('if [ "$DRY_RUN" -eq 1 ]; then')
    gh_create_pos = code.find("gh release create")
    report(
        0 <= dry_run_pos < gh_create_pos
        and "gh release upload" not in code
        and "--clobber" not in code
        and '--target "$TARGET_COMMIT"' in code,
        "--dry-run exits before gh release create, never clobbers existing releases, and pins --target",
    )
    report(
        "v${VERSION}-personal.${BUILD}" in code
        and "!contains(github.ref_name, '-personal')" in release_yml,
        "personal tags use vVERSION-personal.BUILD and release.yml skips -personal tags",
    )

    # Confirm no workflow invokes publish-personal-update.sh.
    for wf in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
        report(
            "publish-personal-update.sh" not in wf.read_text(encoding="utf-8"),
            f"{wf.name} never invokes publish-personal-update.sh",
        )
    cci = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    report(
        "publish-personal-update.sh" not in cci,
        ".circleci/config.yml never invokes publish-personal-update.sh",
    )


def check_cli_and_identity_guards() -> None:
    if not SCRIPT.is_file():
        return

    # 1. --help exits 0 cleanly without side effects.
    help_res = subprocess.run(  # nosec B603
        ["/bin/bash", str(SCRIPT), "--help"],
        capture_output=True,
        text=True,
        timeout=10,
    )
    report(
        help_res.returncode == 0 and "--dry-run" in help_res.stdout and "--identity" in help_res.stdout,
        "--help prints usage including --dry-run and --identity and exits 0",
        f"rc={help_res.returncode}",
    )

    # 2. Refuses REQUIRE_PRODUCTION_SIGNING=1 or truthy values before doing any work.
    for bad_val in ("1", "true"):
        prod_env = dict(os.environ, REQUIRE_PRODUCTION_SIGNING=bad_val)
        prod_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run"],
            env=prod_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            prod_res.returncode != 0 and f"REQUIRE_PRODUCTION_SIGNING={bad_val}" in prod_res.stderr,
            f"refuses execution when REQUIRE_PRODUCTION_SIGNING={bad_val} is set",
            f"rc={prod_res.returncode} stderr={prod_res.stderr.strip()!r}",
        )

    # 3. Empty option values fail closed instead of silently falling back.
    for flag in ("--identity", "--tag", "--ed-key-file", "--notes-file", "--output-dir"):
        empty_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), flag, ""],
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            empty_res.returncode != 0 and "non-empty" in empty_res.stderr,
            f"rejects empty value for {flag}",
            f"rc={empty_res.returncode} stderr={empty_res.stderr.strip()!r}",
        )

    # 4. Extract resolve_personal_signing_identity and test with a fake `security` CLI.
    raw = SCRIPT.read_text(encoding="utf-8")
    fn_match = re.search(
        r"(?ms)^resolve_personal_signing_identity\(\)\s*\{.*?^\}",
        raw,
    )
    report(fn_match is not None, "defines resolve_personal_signing_identity() helper")
    if not fn_match:
        return

    with tempfile.TemporaryDirectory(prefix="pc-personal-id-test-") as tmp:
        tmp_path = Path(tmp)
        fake_bin = tmp_path / "bin"
        fake_bin.mkdir()
        fake_security = fake_bin / "security"
        fake_security.write_text(
            "#!/bin/bash\n"
            "printf '%s\\n' \"$FAKE_IDENTITIES\"\n",
            encoding="utf-8",
        )
        fake_security.chmod(0o755)

        harness = tmp_path / "harness.sh"
        harness.write_text(
            "#!/bin/bash\nset -euo pipefail\n"
            "RED=''\nNC=''\n"
            + fn_match.group(0)
            + "\nresolve_personal_signing_identity \"$1\"\n",
            encoding="utf-8",
        )
        harness.chmod(0o755)

        one_apple_dev = '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: owner@example.com (TEAM123456)"\n     1 valid identities found'
        two_apple_dev = (
            '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: one@example.com (TEAM111111)"\n'
            '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Apple Development: two@example.com (TEAM222222)"\n'
            '     2 valid identities found'
        )
        dup_apple_dev = (
            '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: dup@example.com (TEAM111111)"\n'
            '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Apple Development: dup@example.com (TEAM111111)"\n'
            '     2 valid identities found'
        )
        only_dev_id = '  1) CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC "Developer ID Application: Org (TEAM999999)"\n     1 valid identities found'
        spoofed_dev_id = '  1) DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD "Developer ID Application: Apple Development: Spoof (TEAM999999)"\n     1 valid identities found'

        base_env = dict(os.environ, PATH=f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}")
        cases = [
            ("", one_apple_dev, True, "auto-resolves single Apple Development identity", "Apple Development: owner@example.com (TEAM123456)"),
            ("", two_apple_dev, False, "rejects ambiguous auto-resolution when multiple Apple Development certs exist", "multiple Apple Development"),
            ("", only_dev_id, False, "rejects auto-resolution when no Apple Development cert exists", "No valid Apple Development"),
            ("", spoofed_dev_id, False, "ignores Developer ID CN containing embedded Apple Development substring", "No valid Apple Development"),
            ("-", one_apple_dev, False, "rejects ad-hoc '-' identity", "Apple Development:"),
            ("Apple Development:", one_apple_dev, False, "rejects bare 'Apple Development:' prefix", "full Apple Development"),
            ("Apple Development:   ", one_apple_dev, False, "rejects whitespace-only suffix after prefix", "full Apple Development"),
            ("Developer ID Application: Org (TEAM999999)", only_dev_id, False, "rejects Developer ID identity in personal script", "Apple Development:"),
            ("Apple Development: owner@example.com\nEvil", one_apple_dev, False, "rejects LF newline in identity", "newlines"),
            ("Apple Development: owner@example.com\rEvil", one_apple_dev, False, "rejects CR newline in identity", "newlines"),
            ("Apple Development: missing@example.com (NONE)", one_apple_dev, False, "rejects Apple Development identity absent from keychain", "could not find"),
            ("Apple Development: dup@example.com (TEAM111111)", dup_apple_dev, False, "rejects duplicate identical Apple Development CNs", "found 2"),
            ("Apple Development: two@example.com (TEAM222222)", two_apple_dev, True, "accepts explicit Apple Development identity when multiple exist", "Apple Development: two@example.com (TEAM222222)"),
        ]
        for arg, fake_out, expect_ok, label, expected_text in cases:
            env = dict(base_env, FAKE_IDENTITIES=fake_out)
            res = subprocess.run(  # nosec B603
                ["/bin/bash", str(harness), arg],
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            combined = res.stdout + res.stderr
            ok = (res.returncode == 0) == expect_ok and (expected_text in combined)
            report(ok, f"resolve_personal_signing_identity {label}", f"rc={res.returncode} out={res.stdout.strip()!r} err={res.stderr.strip()!r}")


def main() -> int:
    for section in (check_static_contract, check_cli_and_identity_guards):
        try:
            section()
        except Exception as error:
            report(False, f"section crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
