#!/usr/bin/env python3
"""Static and behavioral contract tests for scripts/publish-personal-update.sh.

Run: python3 scripts/test_publish_personal_update.py

Verifies that the owner-only personal Sparkle update publisher:
  * Passes bash -n syntax check and enables set -euo pipefail.
  * Fails closed when REQUIRE_PRODUCTION_SIGNING is set to any non-0 value.
  * Requires a single unambiguous anonymous self-signed Code Signing certificate
    (default CN "PathChanger Local Signing", strictly CN-only with zero email/SAN/O/L/ST/C
    and Code Signing X509v3 EKU; rejecting Apple Development, Developer ID, ad-hoc "-",
    emails, personal DN attributes, spoofed CN text, CA-signed certs, newlines, missing,
    or duplicate identities) and passes the exact resolved SHA-1 to build-app-bundle.sh.
  * Isolates personal updates into --prerelease tags (vX.Y.Z-personal.B + personal-feed)
    so public users on /releases/latest/download/appcast.xml never receive un-notarized
    personal builds, and release.yml skips prereleases and personal tags via authoritative
    github.event.release.* payload fields.
  * Pins the same Sparkle version and SHA-256 as release.yml, enforces bounded curl
    timeouts, and verifies the checksum before extracting Sparkle tools.
  * Captures codesign/xattr outputs fail-closed (no SIGPIPE grep -q, no inverted grep -vq,
    no fail-open `if xattr ... | grep`) and rejects FinderInfo/ResourceFork/quarantine/fpfs#P
    without false-failing on kernel-protected com.apple.provenance.
  * Verifies arm64, @rpath/Sparkle.framework, bundled personal-feed SUFeedURL, single
    self-signed Authority on both app and Sparkle.framework, absence of Hardened Runtime
    flag and email/Apple-ID metadata (excluding Executable path), persistent leaf|root
    cert-hash Designated Requirement pinned to IDENTITY_SHA (no cdhash), en/ja localization
    resolution, and CryptoKit Ed25519 signature verification against SUPublicEDKey.
  * Checks full porcelain status (including untracked files), serializes via OS fcntl.flock
    with inherited-FD ownership verification, verifies tag build suffix + local/remote tag
    commit match + pushed HEAD, publishes via draft->verify->publish + FEED_ONLY_RECOVERY,
    and exits 0 inside --dry-run before gh release.
"""

from __future__ import annotations

import fcntl
import os
import re
import stat
import subprocess  # nosec B404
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
    joined = re.sub(r"\\[ \t]*\n[ \t]*", " ", code)

    report("set -euo pipefail" in code, "enables set -euo pipefail")
    report(
        "REQUIRE_PRODUCTION_SIGNING" in code,
        "explicitly checks and refuses non-zero REQUIRE_PRODUCTION_SIGNING",
    )
    report("--repo)" not in code, "does not expose broken --repo override")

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

    curl_lines = [line for line in joined.splitlines() if "curl " in line]
    report(
        bool(curl_lines)
        and all(
            "--connect-timeout" in line
            and "--max-time" in line
            and "--speed-time" in line
            and "--speed-limit" in line
            for line in curl_lines
        ),
        "curl Sparkle download enforces connect, max, low-speed time, and low-speed limit timeouts",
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
        "scripts/check_sparkle_build.py" in code and "--channel personal" in joined,
        "checks CFBundleVersion monotonicity in isolated --channel personal",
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
        and "@rpath/Sparkle.framework" in code
        and 'BUNDLED_FEED="$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL"' in code,
        "verifies arm64, Sparkle rpath, requirements-location.lock, and bundled personal-feed SUFeedURL",
    )
    report(
        '"Settings"' in code and '"設定"' in code,
        "verifies en/ja localization key resolution (Settings / 設定)",
    )
    report(
        "grep -vq" not in code
        and re.search(r"codesign\s+-dv[^\n]*\|\s*grep\s+-q", code) is None
        and "CODESIGN_INFO=" in code
        and "SPARKLE_CODESIGN_INFO=" in code
        and "CODESIGN_NO_EXEC=" in code
        and "DR_INFO=" in code
        and "DR_REQ_LINES=" in code
        and "Identifier=com.pathchanger.app" in code
        and "Authority=${IDENTITY}" in code
        and "APP_AUTH_COUNT=" in code
        and "flags=.*runtime" in code
        and "Signature=adhoc" in code
        and "cdhash" in code
        and r'certificate (leaf|root) = H\"${IDENTITY_SHA}\"' in code,
        "verifies app & Sparkle Authority, single Authority, no Hardened Runtime, DR_REQ_LINES cdhash filter, exact leaf|root IDENTITY_SHA DR, and zero email/Apple-ID leakage",
    )
    report(
        re.search(r"(?m)^\s*if\s+xattr\b", code) is None
        and 'APP_XATTRS="$(xattr -lr "$APP")"' in code
        and 'DMG_XATTRS="$(xattr -l "$DMG_PATH")"' in code
        and 'xattr -lr "$APP" 2>/dev/null' not in code
        and 'xattr -l "$DMG_PATH" 2>/dev/null' not in code
        and "com\\.apple\\.(FinderInfo|ResourceFork|quarantine|fileprovider\\.fpfs#P)" in code
        and "provenance" not in code,
        "captures xattr output fail-closed and rejects FinderInfo/ResourceFork/quarantine/fpfs#P without failing on kernel-protected com.apple.provenance",
    )
    report(
        '"$(git status --porcelain)"' in code and "--untracked-files=no" not in code,
        "clean-tree check inspects full porcelain status including untracked files",
    )
    report(
        '[ "$TAG_BUILD" = "$BUILD" ]' in code
        and "git ls-remote --tags origin" in code
        and "git rev-parse --verify -q \"refs/tags/${TAG}^{commit}\"" in code
        and "git branch -r --contains \"$TARGET_COMMIT\"" in code,
        "verifies tag build suffix, pushed HEAD, and local/remote tag commit match",
    )
    report(
        "fcntl.flock" in code
        and "LOCK_EX | fcntl.LOCK_NB" in code
        and "os.fstat(fd)" in code
        and "os.lstat(lock_file)" in code
        and "os.O_NOFOLLOW" in code
        and "os.pread(fd, 64, 0)" in code
        and "unset PATHCHANGER_PERSONAL_LOCK_FD" in code,
        "serializes concurrent personal publishes with O_NOFOLLOW + atomic OS fcntl.flock lock and validates inherited FD ownership",
    )
    report(
        "FEED_ONLY_RECOVERY=1" in code
        and "FEED_IS_DRAFT" in code
        and 'gh release edit "$PERSONAL_FEED_TAG" --repo "$REPO" --draft=false --prerelease' in code,
        "supports feed-only recovery on missing or draft personal-feed and publishes personal-feed cleanly",
    )
    report(
        "un-notarized" in raw.lower() or "not notarized" in raw.lower(),
        "release notes clearly state the personal build is not Apple-notarized",
    )
    build_lines = [line for line in joined.splitlines() if "build-app-bundle.sh" in line]
    report(
        bool(build_lines)
        and all("REQUIRE_PRODUCTION_SIGNING=1" not in line for line in build_lines)
        and all("REQUIRE_PRODUCTION_SIGNING=0" in line for line in build_lines)
        and all("env -u SIGNING_KEYCHAIN_PATH" in line for line in build_lines)
        and not re.search(r"(?m)^\s*(?:export\s+)?REQUIRE_PRODUCTION_SIGNING=1\b", code),
        "explicitly passes REQUIRE_PRODUCTION_SIGNING=0 (never 1) and clears SIGNING_KEYCHAIN_PATH for build-app-bundle.sh",
    )

    dry_run_block = re.search(r'(?ms)if \[ "\$DRY_RUN" -eq 1 \]; then(.*?)^fi', code)
    step8_pos = code.find('Step 8: Publishing isolated prerelease')
    step8_create_pos = code.find("gh release create", step8_pos) if step8_pos >= 0 else -1
    report(
        bool(dry_run_block)
        and "exit 0" in dry_run_block.group(1)
        and 0 <= dry_run_block.start() < dry_run_block.end() < step8_create_pos,
        "--dry-run block contains exit 0 strictly before Step 8 gh release create",
    )

    gh_create_lines = [line for line in joined.splitlines() if "gh release create" in line]
    report(
        len(gh_create_lines) == 2
        and all("--prerelease" in line for line in gh_create_lines)
        and all('--target "$TARGET_COMMIT"' in line for line in gh_create_lines)
        and any("--draft" in line for line in gh_create_lines),
        "every gh release create marks --prerelease and --target HEAD, using --draft for versioned publish",
    )
    report(
        "v${VERSION}-personal.${BUILD}" in code
        and "!github.event.release.prerelease" in release_yml
        and "!contains(github.event.release.tag_name, '-personal')" in release_yml
        and "github.event.release.tag_name != 'personal-feed'" in release_yml,
        "personal builds publish only as prereleases and release.yml guards on authoritative github.event.release.*",
    )

    # Confirm central prohibition in CLAUDE.md §10 includes scripts/publish-personal-update.sh.
    claude_md = (ROOT / "CLAUDE.md").read_text(encoding="utf-8")
    report(
        "publish-personal-update.sh" in claude_md,
        "CLAUDE.md §10 central prohibited-scripts list includes publish-personal-update.sh",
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

    clean_env = {k: v for k, v in os.environ.items() if k != "REQUIRE_PRODUCTION_SIGNING"}

    # 1. --help exits 0 cleanly without side effects.
    help_res = subprocess.run(  # nosec B603
        ["/bin/bash", str(SCRIPT), "--help"],
        env=clean_env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    report(
        help_res.returncode == 0 and "--dry-run" in help_res.stdout and "--identity" in help_res.stdout,
        "--help prints usage including --dry-run and --identity and exits 0",
        f"rc={help_res.returncode}",
    )

    # 2. Refuses any set REQUIRE_PRODUCTION_SIGNING value other than "0" (including empty "") before doing any work.
    for bad_val in ("", "1", "2", "true", "false", "yes"):
        prod_env = dict(clean_env, REQUIRE_PRODUCTION_SIGNING=bad_val)
        prod_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run"],
            env=prod_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            prod_res.returncode != 0 and f"REQUIRE_PRODUCTION_SIGNING='{bad_val}'" in prod_res.stderr,
            f"refuses execution when REQUIRE_PRODUCTION_SIGNING={bad_val!r} is set",
            f"rc={prod_res.returncode} stderr={prod_res.stderr.strip()!r}",
        )

    # 3. Empty option values and removed --repo flag fail closed.
    for flag in ("--identity", "--tag", "--ed-key-file", "--notes-file", "--output-dir"):
        empty_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), flag, ""],
            env=clean_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            empty_res.returncode != 0 and "non-empty" in empty_res.stderr,
            f"rejects empty value for {flag}",
            f"rc={empty_res.returncode} stderr={empty_res.stderr.strip()!r}",
        )
    repo_res = subprocess.run(  # nosec B603
        ["/bin/bash", str(SCRIPT), "--repo", "other/repo"],
        env=clean_env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    report(
        repo_res.returncode != 0 and "unknown argument" in repo_res.stderr,
        "rejects removed --repo flag",
        f"rc={repo_res.returncode} stderr={repo_res.stderr.strip()!r}",
    )

    # 4. Extract resolve_personal_signing_identity and test with real /usr/bin/openssl certs
    #    via a fake `security` CLI.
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

        def make_self_signed(name: str, cn: str, extra_dn: str = "", include_eku: bool = True, san: str = "") -> tuple[Path, str]:
            cfg = tmp_path / f"{name}.cnf"
            eku_line = "extendedKeyUsage=critical,codeSigning\n" if include_eku else ""
            san_line = f"subjectAltName={san}\n" if san else ""
            cfg.write_text(
                "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
                f"[dn]\nCN={cn}\n{extra_dn}\n"
                f"[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n{eku_line}{san_line}",
                encoding="utf-8",
            )
            pem = tmp_path / f"{name}.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / f"{name}.key"), "-out", str(pem),
                 "-days", "365", "-config", str(cfg)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            fp = subprocess.check_output(  # nosec B603
                ["/usr/bin/openssl", "x509", "-in", str(pem), "-noout", "-fingerprint", "-sha1"],
                text=True, timeout=10,
            ).split("=", 1)[1].strip().replace(":", "").upper()
            return pem, fp

        default_pem, default_sha = make_self_signed("default", "PathChanger Local Signing")
        custom_pem, custom_sha = make_self_signed("custom", "Example Local Signer")
        email_dn_pem, email_dn_sha = make_self_signed("emaildn", "PathChanger Local Signing", extra_dn="emailAddress=leak@example.com")
        email_san_pem, email_san_sha = make_self_signed("emailsan", "PathChanger Local Signing", san="email:leak@example.com")
        org_dn_pem, org_dn_sha = make_self_signed("orgdn", "PathChanger Local Signing", extra_dn="O=Personal Real Name\nL=Personal City")
        no_eku_pem, no_eku_sha = make_self_signed("noeku", "PathChanger Local Signing", include_eku=False)

        # CA-signed cert (subject != issuer) AND same-DN cert signed by a DIFFERENT CA key
        ca_pem = tmp_path / "ca.pem"
        ca_key = tmp_path / "ca.key"
        subprocess.run(  # nosec B603
            ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", str(ca_key), "-out", str(ca_pem), "-days", "365", "-subj", "/CN=External CA"],
            check=True, capture_output=True, text=True, timeout=20,
        )
        leaf_csr = tmp_path / "leaf.csr"
        leaf_ext = tmp_path / "leaf.ext"
        leaf_ext.write_text("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n", encoding="utf-8")
        subprocess.run(  # nosec B603
            ["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
             "-keyout", str(tmp_path / "leaf.key"), "-out", str(leaf_csr), "-subj", "/CN=PathChanger Local Signing"],
            check=True, capture_output=True, text=True, timeout=20,
        )
        leaf_pem = tmp_path / "leaf.pem"
        subprocess.run(  # nosec B603
            ["/usr/bin/openssl", "x509", "-req", "-in", str(leaf_csr),
             "-CA", str(ca_pem), "-CAkey", str(ca_key), "-CAcreateserial",
             "-out", str(leaf_pem), "-days", "365", "-extfile", str(leaf_ext)],
            check=True, capture_output=True, text=True, timeout=20,
        )
        leaf_sha = subprocess.check_output(  # nosec B603
            ["/usr/bin/openssl", "x509", "-in", str(leaf_pem), "-noout", "-fingerprint", "-sha1"],
            text=True, timeout=10,
        ).split("=", 1)[1].strip().replace(":", "").upper()

        samedn_ca_pem = tmp_path / "samedn_ca.pem"
        samedn_ca_key = tmp_path / "samedn_ca.key"
        subprocess.run(  # nosec B603
            ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", str(samedn_ca_key), "-out", str(samedn_ca_pem), "-days", "365", "-subj", "/CN=PathChanger Local Signing"],
            check=True, capture_output=True, text=True, timeout=20,
        )
        samedn_pem = tmp_path / "samedn.pem"
        subprocess.run(  # nosec B603
            ["/usr/bin/openssl", "x509", "-req", "-in", str(leaf_csr),
             "-CA", str(samedn_ca_pem), "-CAkey", str(samedn_ca_key), "-CAcreateserial",
             "-out", str(samedn_pem), "-days", "365", "-extfile", str(leaf_ext)],
            check=True, capture_output=True, text=True, timeout=20,
        )
        samedn_sha = subprocess.check_output(  # nosec B603
            ["/usr/bin/openssl", "x509", "-in", str(samedn_pem), "-noout", "-fingerprint", "-sha1"],
            text=True, timeout=10,
        ).split("=", 1)[1].strip().replace(":", "").upper()

        certs_bundle = tmp_path / "certs.bundle"
        bundle_parts = []
        for sha, pem in (
            (default_sha, default_pem),
            (custom_sha, custom_pem),
            (email_dn_sha, email_dn_pem),
            (email_san_sha, email_san_pem),
            (org_dn_sha, org_dn_pem),
            (no_eku_sha, no_eku_pem),
            (leaf_sha, leaf_pem),
            (samedn_sha, samedn_pem),
        ):
            bundle_parts.append(f"SHA-1 hash: {sha}\n" + pem.read_text(encoding="utf-8"))
        certs_bundle.write_text("\n".join(bundle_parts), encoding="utf-8")

        fake_security = fake_bin / "security"
        fake_security.write_text(
            "#!/bin/bash\n"
            "case \"$1\" in\n"
            "  find-identity) printf '%s\\n' \"$FAKE_IDENTITIES\" ;;\n"
            f"  find-certificate) cat {str(certs_bundle)!r} ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_security.chmod(0o755)

        harness = tmp_path / "harness.sh"
        harness.write_text(
            "#!/bin/bash\nset -euo pipefail\n"
            "RED=''\nNC=''\n"
            'DEFAULT_IDENTITY="PathChanger Local Signing"\n'
            + fn_match.group(0)
            + "\nresolve_personal_signing_identity \"$1\"\n",
            encoding="utf-8",
        )
        harness.chmod(0o755)

        default_present = (
            f'  1) {default_sha} "PathChanger Local Signing"\n'
            '  2) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: owner@example.com (TEAM123456)"\n'
            '     2 valid identities found'
        )
        only_apple_dev = '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: owner@example.com (TEAM123456)"\n     1 valid identities found'
        dup_default = (
            f'  1) {default_sha} "PathChanger Local Signing"\n'
            f'  2) {custom_sha} "PathChanger Local Signing"\n'
            '     2 valid identities found'
        )
        custom_present = f'  1) {custom_sha} "Example Local Signer"\n     1 valid identities found'
        email_dn_present = f'  1) {email_dn_sha} "PathChanger Local Signing"\n     1 valid identities found'
        email_san_present = f'  1) {email_san_sha} "PathChanger Local Signing"\n     1 valid identities found'
        org_dn_present = f'  1) {org_dn_sha} "PathChanger Local Signing"\n     1 valid identities found'
        no_eku_present = f'  1) {no_eku_sha} "PathChanger Local Signing"\n     1 valid identities found'
        ca_signed_present = f'  1) {leaf_sha} "PathChanger Local Signing"\n     1 valid identities found'
        samedn_diffkey_present = f'  1) {samedn_sha} "PathChanger Local Signing"\n     1 valid identities found'

        base_env = dict(os.environ, PATH=f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}")
        cases = [
            ("", default_present, True, "auto-resolves fixed 'PathChanger Local Signing' even when Apple Development also exists", f"PathChanger Local Signing\t{default_sha}"),
            ("PathChanger Local Signing", default_present, True, "accepts explicit fixed 'PathChanger Local Signing' identity", f"PathChanger Local Signing\t{default_sha}"),
            ("", only_apple_dev, False, "refuses auto-resolution when only Apple Development exists (never leaks Apple ID email)", "PathChanger Local Signing"),
            ("", dup_default, False, "rejects duplicate default PathChanger Local Signing certs", "found 2"),
            ("Example Local Signer", custom_present, False, "rejects arbitrary caller-supplied CN (prevents real names in public release metadata)", "fixed non-identifying CN"),
            ("-", default_present, False, "rejects ad-hoc '-' identity", "self-signed"),
            ("Apple Development: owner@example.com (TEAM123456)", default_present, False, "rejects Apple Development identity (prevents personal email leak)", "anonymous self-signed"),
            ("apple development: lowercase", default_present, False, "rejects lowercase Apple Development prefix", "anonymous self-signed"),
            ("Developer ID Application: Org (TEAM999999)", default_present, False, "rejects Developer ID identity in personal script", "anonymous self-signed"),
            ("Mac Developer: Someone", default_present, False, "rejects Mac Developer identity", "anonymous self-signed"),
            ("owner@example.com", default_present, False, "rejects identity containing '@' email", "email"),
            ("PathChanger\nEvil", default_present, False, "rejects LF newline in identity", "newlines"),
            ("PathChanger\rEvil", default_present, False, "rejects CR newline in identity", "newlines"),
            ("", email_dn_present, False, "rejects self-signed cert containing emailAddress in Subject", "email"),
            ("", email_san_present, False, "rejects self-signed cert containing email in SubjectAltName", "email"),
            ("", org_dn_present, False, "rejects self-signed cert containing personal O=/L= Subject DN attributes", "unexpected Subject DN"),
            ("", no_eku_present, False, "rejects self-signed cert lacking Code Signing EKU", "Code Signing"),
            ("", ca_signed_present, False, "rejects CA-signed non-self-signed certificate", "self-signed"),
            ("", samedn_diffkey_present, False, "rejects same-DN certificate signed by a different key (cryptographic check)", "cryptographic self-signature"),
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
            if expect_ok:
                ok = res.returncode == 0 and res.stdout == f"{expected_text}\n"
            else:
                ok = res.returncode != 0 and (expected_text in res.stderr)
            report(ok, f"resolve_personal_signing_identity {label}", f"rc={res.returncode} out={res.stdout!r} err={res.stderr.strip()!r}")

    # 6. Spoofed PATHCHANGER_PERSONAL_LOCK_FD must NOT bypass a held personal-release.lock.
    #    Pass a forbidden Developer ID so even a regression stops before Step 1 (no build/network).
    with tempfile.TemporaryDirectory() as tmp_home:
        lock_dir = Path(tmp_home) / ".local" / "state" / "pathchanger"
        lock_dir.mkdir(parents=True, exist_ok=True)
        lock_file = lock_dir / "personal-release.lock"
        lock_fd = os.open(lock_file, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.ftruncate(lock_fd, 0)
            os.write(lock_fd, b"999999\n")
            for spoof_val in ("", "1", "99", "not-a-number"):
                spoof_env = dict(clean_env, HOME=tmp_home)
                if spoof_val:
                    spoof_env["PATHCHANGER_PERSONAL_LOCK_FD"] = spoof_val
                else:
                    spoof_env.pop("PATHCHANGER_PERSONAL_LOCK_FD", None)
                lock_res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(SCRIPT), "--dry-run", "--identity", "Developer ID Application: Guard"],
                    env=spoof_env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                report(
                    lock_res.returncode != 0 and "already running (PID 999999)" in lock_res.stderr,
                    f"lock rejects concurrent run with PATHCHANGER_PERSONAL_LOCK_FD={spoof_val!r}",
                    f"rc={lock_res.returncode} err={lock_res.stderr.strip()!r}",
                )
        finally:
            os.close(lock_fd)

    # 6b. Symlinked personal-release.lock must fail closed via O_NOFOLLOW without corrupting its target.
    with tempfile.TemporaryDirectory() as tmp_home:
        lock_dir = Path(tmp_home) / ".local" / "state" / "pathchanger"
        lock_dir.mkdir(parents=True, exist_ok=True)
        victim_file = Path(tmp_home) / "lock-victim.txt"
        victim_file.write_text("keep-intact\n", encoding="utf-8")
        lock_file = lock_dir / "personal-release.lock"
        lock_file.symlink_to(victim_file)
        sym_env = dict(clean_env, HOME=tmp_home)
        sym_env.pop("PATHCHANGER_PERSONAL_LOCK_FD", None)
        sym_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run", "--identity", "Developer ID Application: Guard"],
            env=sym_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            sym_res.returncode != 0
            and "cannot be opened safely" in sym_res.stderr
            and victim_file.read_text(encoding="utf-8") == "keep-intact\n",
            "refuses symlinked personal-release.lock via O_NOFOLLOW without corrupting symlink target",
            f"rc={sym_res.returncode} err={sym_res.stderr.strip()!r} victim={victim_file.read_text(encoding='utf-8')!r}",
        )

    # 7. Real lock acquisition re-execs and passes FD ownership validation (reaches identity guard,
    #    never loops infinitely, and releases the lock on exit).
    with tempfile.TemporaryDirectory() as tmp_home:
        probe_env = dict(clean_env, HOME=tmp_home)
        probe_env.pop("PATHCHANGER_PERSONAL_LOCK_FD", None)
        probe_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run", "--identity", "Developer ID Application: Guard"],
            env=probe_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            probe_res.returncode != 0 and "anonymous self-signed" in probe_res.stderr,
            "lock acquisition + inherited FD validation completes cleanly and proceeds to identity guard",
            f"rc={probe_res.returncode} err={probe_res.stderr.strip()!r}",
        )
        lock_file = Path(tmp_home) / ".local" / "state" / "pathchanger" / "personal-release.lock"
        lock_fd = os.open(lock_file, os.O_RDWR)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            released = True
        except BlockingIOError:
            released = False
        finally:
            os.close(lock_fd)
        report(released, "kernel releases personal-release.lock automatically when script exits")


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
