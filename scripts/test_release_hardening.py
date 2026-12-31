#!/usr/bin/env python3
"""Static and behavioral tests for release packaging & workflow hardening (BL-001 / AUDIT-06, BL-010 / AUDIT-05).

Run: python3 scripts/test_release_hardening.py
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import re
# Test harness invokes fixed /bin/bash and /usr/bin/env python3 with shell=False.
import subprocess  # nosec B404
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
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


def join_continuations(text: str) -> list[str]:
    """Join backslash-continued shell lines into logical commands."""
    commands: list[str] = []
    buf = ""
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            if buf:
                commands.append(buf)
                buf = ""
            continue
        if line.endswith("\\"):
            buf += line[:-1].rstrip() + " "
        else:
            buf += line
            commands.append(buf)
            buf = ""
    if buf:
        commands.append(buf)
    return commands


def check_build_app_bundle() -> None:
    script_path = ROOT / "build-app-bundle.sh"
    raw = script_path.read_text(encoding="utf-8")
    code = strip_comments(raw)
    cmds = join_continuations(raw)

    # Fixed /bin/bash syntax check of tracked build script.
    syntax = subprocess.run(  # nosec B603
        ["/bin/bash", "-n", str(script_path)], capture_output=True, text=True
    )
    report(syntax.returncode == 0, "build-app-bundle.sh passes bash -n", syntax.stderr.strip())

    # 1. Never pass --deep to codesign when signing (verification --verify --deep is allowed).
    sign_cmds = [c for c in cmds if "codesign " in c and "--sign" in c]
    deep_sign_cmds = [c for c in sign_cmds if "--deep" in c]
    report(len(sign_cmds) >= 5, "build-app-bundle.sh signs nested components individually", f"found {len(sign_cmds)} sign commands")
    report(not deep_sign_cmds, "build-app-bundle.sh never uses deprecated --deep for codesign --sign", "; ".join(deep_sign_cmds))

    # 2. Production signing signs inside-out with --options runtime and --timestamp on every component,
    #    while local self-signed signing (strictly non-production, distinct LOCAL_SELF_SIGNED_IDENTITY)
    #    signs inside-out with --timestamp=none and never uses --deep or --options runtime.
    prod_sign_cmds = [c for c in sign_cmds if '"$SIGNING_IDENTITY"' in c]
    self_signed_cmds = [c for c in sign_cmds if '"$LOCAL_SELF_SIGNED_IDENTITY"' in c]
    report(len(prod_sign_cmds) >= 5, "production signing covers XPCs, Autoupdate, Updater.app, Sparkle.framework, and app", f"found {len(prod_sign_cmds)}")
    missing_hardened = [c for c in prod_sign_cmds if "--options runtime" not in c or "--timestamp" not in c]
    report(not missing_hardened, "every production codesign invocation passes --options runtime and --timestamp", "; ".join(missing_hardened))
    report(
        len(self_signed_cmds) >= 5
        and all(
            "--timestamp=none" in c
            and "--options runtime" not in c
            and "--deep" not in c
            and "SIGNING_KEYCHAIN_ARGS" in c
            for c in self_signed_cmds
        ),
        "local self-signed signing covers XPCs, Autoupdate, Updater.app, Sparkle.framework, and app inside-out with --timestamp=none and SIGNING_KEYCHAIN_ARGS (no --options runtime, no --deep)",
        f"found {len(self_signed_cmds)}: {'; '.join(self_signed_cmds)}",
    )
    def first_ss_idx(needle: str) -> int:
        for i, cmd in enumerate(self_signed_cmds):
            if needle in cmd:
                return i
        return -1
    ss_order_ok = (
        0 <= first_ss_idx('"$xpc"') < first_ss_idx("Autoupdate") < first_ss_idx("Updater.app")
        < first_ss_idx('"$FRAMEWORKS_DIR/Sparkle.framework"') < first_ss_idx('"$APP_DIR"')
    )
    report(
        ss_order_ok,
        "local self-signed codesign order is inside-out (XPCs -> Autoupdate -> Updater.app -> Sparkle.framework -> app)",
    )
    for bad_rps in ("", "true", "yes", "2"):
        bad_rps_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(script_path), "-"],
            env=dict(os.environ, REQUIRE_PRODUCTION_SIGNING=bad_rps),
            capture_output=True, text=True, timeout=10,
        )
        report(
            bad_rps_res.returncode != 0 and "must be 0 or 1" in bad_rps_res.stderr,
            f"build-app-bundle.sh fails closed when REQUIRE_PRODUCTION_SIGNING={bad_rps!r}",
            f"rc={bad_rps_res.returncode} err={bad_rps_res.stderr.strip()!r}",
        )

    # Inside-out ordering in production signing commands: XPCs -> Autoupdate -> Updater.app -> Sparkle.framework -> APP_DIR
    def first_idx(needle: str) -> int:
        for i, cmd in enumerate(prod_sign_cmds):
            if needle in cmd:
                return i
        return -1

    xpc_i = first_idx('"$xpc"')
    autoupdate_i = first_idx("Autoupdate")
    updater_i = first_idx("Updater.app")
    framework_i = first_idx('"$FRAMEWORKS_DIR/Sparkle.framework"')
    app_i = first_idx('"$APP_DIR"')
    order_ok = 0 <= xpc_i < autoupdate_i < updater_i < framework_i < app_i
    report(
        order_ok,
        "production codesign order is inside-out (XPCs -> Autoupdate -> Updater.app -> Sparkle.framework -> app)",
        f"indices={(xpc_i, autoupdate_i, updater_i, framework_i, app_i)}",
    )

    # 3. Missing scripts/location_bridge.py fails closed.
    bridge_block = re.search(r'if \[ -f "scripts/location_bridge\.py" \]; then(.*?)^fi', code, re.M | re.S)
    report(
        bool(bridge_block) and "exit 1" in bridge_block.group(1),
        "build-app-bundle.sh fails closed when scripts/location_bridge.py is missing",
    )

    # 4. Missing entitlements under REQUIRE_PRODUCTION_SIGNING=1 fails closed.
    ent_guard = re.search(
        r'if \[ ! -f "\$ENTITLEMENTS_FILE" \][^\n]*REQUIRE_PRODUCTION_SIGNING[^\n]*then(.*?)^fi',
        code,
        re.M | re.S,
    )
    report(
        bool(ent_guard) and "exit 1" in ent_guard.group(1),
        "build-app-bundle.sh fails closed when entitlements file is missing under REQUIRE_PRODUCTION_SIGNING=1",
    )

    # 5. Deterministic Sparkle.framework resolution prefers $BUILD_BIN_PATH and avoids blind `find .build -name "Sparkle.framework"`.
    report(
        '"$BUILD_BIN_PATH/Sparkle.framework"' in code,
        "build-app-bundle.sh checks $BUILD_BIN_PATH/Sparkle.framework first",
    )
    report(
        'find .build -name "Sparkle.framework"' not in code,
        "build-app-bundle.sh does not blindly grab the first Sparkle.framework anywhere under .build",
    )

    # 6. REQUIRE_PRODUCTION_SIGNING=1 enforces a Developer ID Application identity (rejecting Apple Development, empty, "-").
    fn_match = re.search(
        r"(?ms)^validate_production_signing_identity\(\)\s*\{.*?^\}",
        raw,
    )
    prod_guard_call = re.search(
        r'if \[ "\$REQUIRE_PRODUCTION_SIGNING" = "1" \]; then\s+validate_production_signing_identity "\$SIGNING_IDENTITY"\s*\|\|\s*exit 1\s+fi',
        code,
        re.S,
    )
    report(bool(fn_match), "build-app-bundle.sh defines validate_production_signing_identity()")
    report(
        bool(prod_guard_call),
        "build-app-bundle.sh invokes validate_production_signing_identity under REQUIRE_PRODUCTION_SIGNING=1",
    )
    if fn_match:
        fn_body = fn_match.group(0)
        dev_id_sha = "A" * 40
        apple_dev_sha = "B" * 40
        spoofed_sha = "C" * 40
        missing_sha = "D" * 40
        custom_dev_id_sha = "E" * 40
        with tempfile.TemporaryDirectory(prefix="pathchanger-signing-guard-") as tmp_dir:
            tmp_path = Path(tmp_dir)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            keychain_log = tmp_path / "keychain.log"
            custom_keychain = str(tmp_path / "custom.keychain-db")
            fake_security = fake_bin / "security"
            fake_security.write_text(
                "#!/bin/bash\n"
                "printf '%s\\n' \"$*\" >> " + repr(str(keychain_log)) + "\n"
                "if [ \"${5:-}\" = " + repr(custom_keychain) + " ]; then\n"
                "cat <<'EOF'\n"
                f'  1) {custom_dev_id_sha} "Developer ID Application: Custom Org (TEAM999999)"\n'
                "     1 valid identities found\n"
                "EOF\n"
                "else\n"
                "cat <<'EOF'\n"
                f'  1) {dev_id_sha} "Developer ID Application: Example Org (TEAM123456)"\n'
                f'  2) {apple_dev_sha} "Apple Development: dev@example.com (TEAM123456)"\n'
                f'  3) {spoofed_sha} "Apple Development: Developer ID Application: spoof (TEAM123456)"\n'
                "     3 valid identities found\n"
                "EOF\n"
                "fi\n",
                encoding="utf-8",
            )
            fake_security.chmod(0o755)
            harness = tmp_path / "harness.sh"
            harness.write_text(
                "#!/bin/bash\nset -euo pipefail\nRED=''\nNC=''\n"
                + fn_body
                + '\nvalidate_production_signing_identity "$1"\n',
                encoding="utf-8",
            )
            harness.chmod(0o755)
            base_env = {
                "PATH": f"{fake_bin}:/usr/bin:/bin",
                "LC_ALL": "C",
            }
            cases = [
                ("", False, "rejects empty identity", {}, ""),
                ("-", False, "rejects ad-hoc '-' identity", {}, ""),
                ("Apple Development: dev@example.com (TEAM123456)", False, "rejects Apple Development name", {}, ""),
                ("Mac Developer: Dev (TEAM123456)", False, "rejects Mac Developer name", {}, ""),
                ("Developer ID Installer: Example Org (TEAM123456)", False, "rejects Developer ID Installer name", {}, ""),
                ("Developer ID Application:", False, "rejects bare Developer ID Application prefix", {}, ""),
                ("Developer ID Application:   ", False, "rejects whitespace-only Developer ID Application suffix", {}, ""),
                ("Developer ID Application: Example Org\nEvil", False, "rejects embedded newline in identity", {}, "must not contain newlines"),
                ("Developer ID Application: Example Org\rEvil", False, "rejects embedded CR in identity", {}, "must not contain newlines"),
                ("Developer ID Application: Missing Org (TEAM000000)", False, "rejects unresolvable Developer ID Application name", {}, "could not find a valid keychain identity"),
                ("Developer ID Application: Example Org (TEAM123456)", True, "accepts valid Developer ID Application name present in keychain", {}, ""),
                ("Developer ID Application: Custom Org (TEAM999999)", False, "rejects custom-keychain name when SIGNING_KEYCHAIN_PATH is unset", {}, "could not find a valid keychain identity"),
                ("Developer ID Application: Custom Org (TEAM999999)", True, "accepts custom-keychain name when SIGNING_KEYCHAIN_PATH is set", {"SIGNING_KEYCHAIN_PATH": custom_keychain}, ""),
                (dev_id_sha, True, "accepts 40-hex SHA-1 without SIGNING_KEYCHAIN_PATH", {}, ""),
                (custom_dev_id_sha.lower(), False, "rejects custom-keychain SHA-1 when SIGNING_KEYCHAIN_PATH is unset", {}, "could not resolve SHA-1"),
                (custom_dev_id_sha.lower(), True, "accepts custom-keychain 40-hex SHA-1 when SIGNING_KEYCHAIN_PATH is set", {"SIGNING_KEYCHAIN_PATH": custom_keychain}, ""),
                (apple_dev_sha, False, "rejects 40-hex SHA-1 resolving to Apple Development", {}, "resolved identity:"),
                (spoofed_sha, False, "rejects 40-hex SHA-1 with embedded Developer ID Application inside Apple Development CN", {}, "resolved identity:"),
                (missing_sha, False, "rejects unresolved 40-hex SHA-1", {}, "could not resolve SHA-1"),
            ]
            for identity, expect_ok, label, extra_env, expected_stderr in cases:
                env = dict(base_env, **extra_env)
                res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(harness), identity],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                stderr_ok = not expected_stderr or expected_stderr in res.stderr
                report(
                    (res.returncode == 0) == expect_ok and stderr_ok,
                    f"validate_production_signing_identity {label}",
                    f"rc={res.returncode} stderr={res.stderr.strip()!r}",
                )
            kc_lines = [line.strip() for line in (keychain_log.read_text(encoding="utf-8") if keychain_log.exists() else "").splitlines()]
            report(
                "find-identity -v -p codesigning" in kc_lines,
                "validate_production_signing_identity queries default keychain when SIGNING_KEYCHAIN_PATH is unset",
                str(kc_lines),
            )
            report(
                f"find-identity -v -p codesigning {custom_keychain}" in kc_lines,
                "validate_production_signing_identity passes SIGNING_KEYCHAIN_PATH to security find-identity",
                str(kc_lines),
            )
    # 7. Production codesign invocations forward SIGNING_KEYCHAIN_PATH via --keychain when set.
    missing_kc_arg = [c for c in prod_sign_cmds if "SIGNING_KEYCHAIN_ARGS" not in c]
    report(
        '--keychain "$SIGNING_KEYCHAIN_PATH"' in code and not missing_kc_arg,
        "every production codesign invocation forwards --keychain when SIGNING_KEYCHAIN_PATH is set",
        "; ".join(missing_kc_arg),
    )

    # 8. Personal Apple Development builds isolate SUFeedURL in the staged bundle Info.plist
    # only when REQUIRE_PRODUCTION_SIGNING != 1; Resources/Info.plist is never mutated.
    feed_block = re.search(
        r'if \[ "\$REQUIRE_PRODUCTION_SIGNING" != "1" \]; then(.*?)^fi',
        code,
        re.M | re.S,
    )
    report(
        bool(feed_block)
        and '"Apple Development:"*)' in feed_block.group(1)
        and "LOCAL_SELF_SIGNED" in feed_block.group(1)
        and "releases/download/personal-feed/appcast.xml" in feed_block.group(1)
        and '"$CONTENTS_DIR/Info.plist"' in feed_block.group(1)
        and "Resources/Info.plist" not in feed_block.group(1),
        "build-app-bundle.sh routes only non-production personal (self-signed or Apple Development) bundles to personal-feed without mutating Resources/Info.plist",
    )

    # 9. is_local_self_signed_identity helper distinguishes genuine self-signed Code Signing certs
    # from Apple-issued, non-self-signed, or non-Code-Signing certs (and never triggers under REQUIRE_PRODUCTION_SIGNING=1).
    self_signed_fn = re.search(r"(?ms)^is_local_self_signed_identity\(\)\s*\{.*?^\}", raw)
    report(bool(self_signed_fn), "build-app-bundle.sh defines is_local_self_signed_identity()")
    if self_signed_fn:
        with tempfile.TemporaryDirectory(prefix="pc-self-signed-check-") as tmp_dir:
            tmp_path = Path(tmp_dir)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            good_cfg = tmp_path / "good.cnf"
            good_cfg.write_text(
                "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
                "[dn]\nCN=PathChanger Local Signing\n"
                "[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n",
                encoding="utf-8",
            )
            good_pem = tmp_path / "good.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "good.key"), "-out", str(good_pem),
                 "-days", "365", "-config", str(good_cfg)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            no_eku_cfg = tmp_path / "noeku.cnf"
            no_eku_cfg.write_text(
                "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
                "[dn]\nCN=Code Signing Spoof\n"
                "[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n",
                encoding="utf-8",
            )
            no_eku_pem = tmp_path / "noeku.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "noeku.key"), "-out", str(no_eku_pem),
                 "-days", "365", "-config", str(no_eku_cfg)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            spoof_apple_cfg = tmp_path / "spoofapple.cnf"
            spoof_apple_cfg.write_text(
                "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
                "[dn]\nCN=Apple Development: Self Signed Spoof\n"
                "[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n",
                encoding="utf-8",
            )
            spoof_apple_pem = tmp_path / "spoofapple.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "spoofapple.key"), "-out", str(spoof_apple_pem),
                 "-days", "365", "-config", str(spoof_apple_cfg)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            leaf_ext = tmp_path / "leaf.ext"
            leaf_ext.write_text("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n", encoding="utf-8")
            # Same-DN cert signed by a DIFFERENT CA key (Subject == Issuer == CN=Same DN Diff Key,
            # NOT cryptographically self-signed).
            samedn_ca_pem = tmp_path / "samedn_ca.pem"
            samedn_ca_key = tmp_path / "samedn_ca.key"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(samedn_ca_key), "-out", str(samedn_ca_pem),
                 "-days", "365", "-subj", "/CN=Same DN Diff Key"],
                check=True, capture_output=True, text=True, timeout=20,
            )
            samedn_csr = tmp_path / "samedn.csr"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "samedn.key"), "-out", str(samedn_csr),
                 "-subj", "/CN=Same DN Diff Key"],
                check=True, capture_output=True, text=True, timeout=20,
            )
            samedn_pem = tmp_path / "samedn.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "x509", "-req", "-in", str(samedn_csr),
                 "-CA", str(samedn_ca_pem), "-CAkey", str(samedn_ca_key), "-CAcreateserial",
                 "-out", str(samedn_pem), "-days", "365", "-extfile", str(leaf_ext)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            # Self-signed cert carrying personal O= metadata (must be rejected as non-anonymous).
            personal_meta_cfg = tmp_path / "personalmeta.cnf"
            personal_meta_cfg.write_text(
                "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n"
                "[dn]\nCN=Personal Meta Local\nO=Real Name Org\n"
                "[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n",
                encoding="utf-8",
            )
            personal_meta_pem = tmp_path / "personalmeta.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "personalmeta.key"), "-out", str(personal_meta_pem),
                 "-days", "365", "-config", str(personal_meta_cfg)],
                check=True, capture_output=True, text=True, timeout=20,
            )
            ca_pem = tmp_path / "ca.pem"
            ca_key = tmp_path / "ca.key"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(ca_key), "-out", str(ca_pem),
                 "-days", "365", "-subj", "/CN=Fake CA"],
                check=True, capture_output=True, text=True, timeout=20,
            )
            leaf_csr = tmp_path / "leaf.csr"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
                 "-keyout", str(tmp_path / "leaf.key"), "-out", str(leaf_csr),
                 "-subj", "/CN=CA Signed Local"],
                check=True, capture_output=True, text=True, timeout=20,
            )
            leaf_pem = tmp_path / "leaf.pem"
            subprocess.run(  # nosec B603
                ["/usr/bin/openssl", "x509", "-req", "-in", str(leaf_csr),
                 "-CA", str(ca_pem), "-CAkey", str(ca_key), "-CAcreateserial",
                 "-out", str(leaf_pem), "-days", "365", "-extfile", str(leaf_ext)],
                check=True, capture_output=True, text=True, timeout=20,
            )

            def sha1_of(pem_path: Path) -> str:
                out = subprocess.check_output(  # nosec B603
                    ["/usr/bin/openssl", "x509", "-in", str(pem_path), "-noout", "-fingerprint", "-sha1"],
                    text=True, timeout=10,
                )
                return out.split("=", 1)[1].strip().replace(":", "").upper()

            good_sha = sha1_of(good_pem)
            no_eku_sha = sha1_of(no_eku_pem)
            leaf_sha = sha1_of(leaf_pem)
            spoof_apple_sha = sha1_of(spoof_apple_pem)
            samedn_sha = sha1_of(samedn_pem)
            personal_meta_sha = sha1_of(personal_meta_pem)

            fake_security = fake_bin / "security"
            fake_security.write_text(
                "#!/bin/bash\n"
                "case \"$1\" in\n"
                "  find-identity)\n"
                '    if [ "${FAKE_SEC_FAIL_CMD:-}" = "find-identity" ]; then exit 1; fi\n'
                "    cat <<'EOF'\n"
                f'  1) {good_sha} "PathChanger Local Signing"\n'
                f'  2) {no_eku_sha} "Code Signing Spoof"\n'
                f'  3) {leaf_sha} "CA Signed Local"\n'
                f'  4) {spoof_apple_sha} "Apple Development: Self Signed Spoof"\n'
                f'  5) {samedn_sha} "Same DN Diff Key"\n'
                f'  6) {personal_meta_sha} "Personal Meta Local"\n'
                '  7) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Apple Development: dev@example.com (TEAM123456)"\n'
                '  8) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Developer ID Application: Org (TEAM123456)"\n'
                "     8 valid identities found\n"
                "EOF\n"
                "    ;;\n"
                "  find-certificate)\n"
                '    if [ "${FAKE_SEC_FAIL_CMD:-}" = "find-certificate" ]; then exit 1; fi\n'
                f'    printf "SHA-1 hash: {good_sha}\\n"\n'
                f'    cat {str(good_pem)!r}\n'
                f'    printf "SHA-1 hash: {no_eku_sha}\\n"\n'
                f'    cat {str(no_eku_pem)!r}\n'
                f'    printf "SHA-1 hash: {leaf_sha}\\n"\n'
                f'    cat {str(leaf_pem)!r}\n'
                f'    printf "SHA-1 hash: {spoof_apple_sha}\\n"\n'
                f'    cat {str(spoof_apple_pem)!r}\n'
                f'    printf "SHA-1 hash: {samedn_sha}\\n"\n'
                f'    cat {str(samedn_pem)!r}\n'
                f'    printf "SHA-1 hash: {personal_meta_sha}\\n"\n'
                f'    cat {str(personal_meta_pem)!r}\n'
                "    ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            fake_security.chmod(0o755)
            harness = tmp_path / "self_signed_harness.sh"
            harness.write_text(
                "#!/bin/bash\nset -euo pipefail\nRED=''\nNC=''\nLOCAL_SELF_SIGNED_SHA=''\n"
                + self_signed_fn.group(0)
                + '\nis_local_self_signed_identity "$1"\nprintf "%s\\n" "$LOCAL_SELF_SIGNED_SHA"\n',
                encoding="utf-8",
            )
            harness.chmod(0o755)
            ss_env = {"PATH": f"{fake_bin}:/usr/bin:/bin", "LC_ALL": "C"}
            for ident, expect_rc, label in (
                ("PathChanger Local Signing", 0, "detects valid self-signed Code Signing CN"),
                (good_sha, 0, "detects valid self-signed Code Signing 40-hex SHA-1"),
                ("Code Signing Spoof", 1, "rejects self-signed cert whose CN says 'Code Signing' but lacks EKU"),
                ("CA Signed Local", 1, "rejects CA-signed non-self-signed cert"),
                ("Same DN Diff Key", 1, "rejects same-DN cert signed by a different key (cryptographic check)"),
                ("Personal Meta Local", 1, "rejects self-signed cert carrying personal O= metadata"),
                (spoof_apple_sha, 1, "rejects 40-hex SHA-1 of self-signed cert using Apple Development CN prefix"),
                ("Apple Development: dev@example.com (TEAM123456)", 1, "does not classify Apple Development as self-signed"),
                ("Developer ID Application: Org (TEAM123456)", 1, "does not classify Developer ID Application as self-signed"),
                ("-", 1, "does not classify ad-hoc '-' as self-signed"),
            ):
                res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(harness), ident],
                    env=ss_env, capture_output=True, text=True, timeout=15,
                )
                ok = res.returncode == expect_rc and (expect_rc != 0 or res.stdout.strip() == good_sha)
                report(
                    ok,
                    f"is_local_self_signed_identity {label}",
                    f"rc={res.returncode} out={res.stdout.strip()!r} err={res.stderr.strip()!r}",
                )
            # Keychain inspection failure must propagate rc=2 on both find-identity and find-certificate
            # (never fall back to generic signing).
            for fail_cmd in ("find-identity", "find-certificate"):
                fail_res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(harness), "PathChanger Local Signing"],
                    env=dict(ss_env, FAKE_SEC_FAIL_CMD=fail_cmd), capture_output=True, text=True, timeout=10,
                )
                report(
                    fail_res.returncode == 2 and "keychain inspection failed" in fail_res.stderr,
                    f"is_local_self_signed_identity propagates rc=2 on security {fail_cmd} failure instead of guessing",
                    f"rc={fail_res.returncode} err={fail_res.stderr.strip()!r}",
                )

    # 10. Absolute APP_BUNDLE_BUILD_ROOT prints clean Location path (no $(pwd)// double slash),
    # and install.sh reports actual signing mode when an identity argument is passed.
    report(
        'Location: ${BLUE}$(pwd)/$APP_DIR' not in code,
        "build-app-bundle.sh formats absolute APP_BUNDLE_BUILD_ROOT cleanly in Location summary",
    )
    install_text = (ROOT / "install.sh").read_text(encoding="utf-8")
    report(
        'if [ "$#" -gt 0 ]' in install_text or 'if [ -n "${1:-}" ]' in install_text,
        "install.sh reflects the passed signing identity instead of always printing ad-hoc",
    )


def check_release_workflows() -> None:
    for wf_name in ("release.yml", "release-validation.yml"):
        text = (ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8")
        code = strip_comments(text)

        # 1. umask 077 and exclusive mktemp before .p12 base64 decode
        cert_section = re.search(r"Import Developer ID Certificate(.*?)Setup Sparkle", code, re.S)
        umask_ok = False
        mktemp_ok = False
        if cert_section:
            body = cert_section.group(1)
            umask_pos = body.find("umask 077")
            mktemp_pos = body.find("mktemp")
            decode_pos = body.find("base64 --decode")
            umask_ok = 0 <= umask_pos < decode_pos
            mktemp_ok = (
                0 <= umask_pos < mktemp_pos < decode_pos
                and 'CERTIFICATE_PATH="$(mktemp ' in body
            )
        report(umask_ok, f"{wf_name} sets umask 077 before decoding .p12 certificate")
        report(mktemp_ok, f"{wf_name} creates .p12 exclusively via mktemp under umask 077")

        # 2. No --password on notarytool argv; secret piped via stdin + env -u + unset before submit
        notary_section = re.search(r"Notarize and Staple DMG(.*?)Validate Gatekeeper", code, re.S)
        notary_body = notary_section.group(1) if notary_section else ""
        report(bool(notary_body), f"{wf_name} has Notarize and Staple DMG step")
        report(
            "--password" not in re.sub(r"--password-stdin\b", "", notary_body),
            f"{wf_name} never passes --password on notarytool argv",
        )
        notary_cmds = join_continuations(notary_body)
        helper_cmd = next((c for c in notary_cmds if "scripts/store-notary-credentials.py" in c), "")
        submit_cmd = next((c for c in notary_cmds if "xcrun notarytool submit" in c), "")
        helper_profile = re.search(r'--profile\s+("?[^"\s]+"?)', helper_cmd)
        submit_profile = re.search(r'--keychain-profile\s+("?[^"\s]+"?)', submit_cmd)
        profiles_match = (
            helper_profile is not None
            and submit_profile is not None
            and helper_profile.group(1) == submit_profile.group(1)
        )
        report(
            bool(helper_cmd)
            and "--password-stdin" in helper_cmd
            and "env -u APPLE_APP_SPECIFIC_PASSWORD" in helper_cmd
            and '--keychain "$SIGNING_KEYCHAIN_PATH"' in helper_cmd
            and '--keychain "$SIGNING_KEYCHAIN_PATH"' in submit_cmd,
            f"{wf_name} pipes credential via stdin with env -u into temporary keychain profile",
        )
        report(
            profiles_match,
            f"{wf_name} uses the exact same profile value for --profile and --keychain-profile",
            f"helper={helper_profile.group(1) if helper_profile else None} "
            f"submit={submit_profile.group(1) if submit_profile else None}",
        )
        helper_pos = notary_body.find("scripts/store-notary-credentials.py")
        unset_pos = notary_body.find("unset APPLE_APP_SPECIFIC_PASSWORD")
        submit_pos = notary_body.find("xcrun notarytool submit")
        report(
            0 <= helper_pos < unset_pos < submit_pos,
            f"{wf_name} unsets APPLE_APP_SPECIFIC_PASSWORD immediately before notarytool submit",
        )
        report(
            "com\\.apple\\.(FinderInfo|ResourceFork|quarantine|fileprovider\\.fpfs#P)" in code
            and "provenance" not in code,
            f"{wf_name} rejects FinderInfo/ResourceFork/quarantine/fpfs#P without failing on com.apple.provenance",
        )

        # 3. Sparkle Ed25519 signature must be cryptographically verified against the built app's
        #    bundled SUPublicEDKey via CryptoKit BEFORE publishing signature output or uploading,
        #    with SPARKLE_PRIVATE_KEY unset immediately after sign_update and before CryptoKit runs.
        sign_pos = code.find('sparkle-tools/bin/sign_update "$DMG_PATH" -f "$KEY_PATH"')
        unset_key_pos = code.find("unset SPARKLE_PRIVATE_KEY")
        plist_pos = code.find('Print :SUPublicEDKey" "$APP_PLIST"')
        crypto_pos = code.find("key.isValidSignature(sig, for: payload)")
        out_pos = code.find('echo "signature=$SIGNATURE" >> "$GITHUB_OUTPUT"')
        report(
            'APP_PLIST="${APP_BUNDLE_BUILD_ROOT}/PathChanger.app/Contents/Info.plist"' in code
            and "Curve25519.Signing.PublicKey(rawRepresentation: pub)" in code
            and 0 <= sign_pos < unset_key_pos < plist_pos < crypto_pos < out_pos,
            f"{wf_name} unsets SPARKLE_PRIVATE_KEY and verifies Sparkle Ed25519 signature against bundled SUPublicEDKey via CryptoKit before emitting signature output",
            f"positions={(sign_pos, unset_key_pos, plist_pos, crypto_pos, out_pos)}",
        )
    cci_text = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    cci_code = strip_comments(cci_text)
    report(
        "com\\.apple\\.(FinderInfo|ResourceFork|quarantine|fileprovider\\.fpfs#P)" in cci_code
        and "provenance" not in cci_code,
        ".circleci/config.yml rejects FinderInfo/ResourceFork/quarantine/fpfs#P without failing on com.apple.provenance",
    )


def _load_notary_helper():
    helper_path = ROOT / "scripts" / "store-notary-credentials.py"
    spec = importlib.util.spec_from_file_location("store_notary_credentials", helper_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load module spec for {helper_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def check_store_notary_credentials_helper() -> None:
    helper = ROOT / "scripts" / "store-notary-credentials.py"
    report(helper.is_file(), "scripts/store-notary-credentials.py exists")
    if not helper.is_file():
        return

    mod = _load_notary_helper()
    # CLI must not expose an arbitrary --command override surface.
    parser_rejects_command = False
    try:
        mod.parse_args([
            "--profile", "p", "--apple-id", "a", "--team-id", "t", "--keychain", "k",
            "--command", "/bin/echo",
        ])
    except SystemExit as exc:
        parser_rejects_command = exc.code != 0
    report(parser_rejects_command, "store-notary-credentials.py CLI does not expose arbitrary --command flag")

    test_value = f"notary-{uuid.uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="pc-notary-test-") as tmp:
        tmp_path = Path(tmp)
        argv_log = tmp_path / "argv.txt"
        secret_log = tmp_path / "received.txt"
        child_env_log = tmp_path / "child-env.txt"
        fake_tool = tmp_path / "fake-notarytool.py"
        fake_tool.write_text(
            "import os, sys\n"
            "from pathlib import Path\n"
            f"Path({str(argv_log)!r}).write_text('\\n'.join(sys.argv[1:]), encoding='utf-8')\n"
            f"Path({str(child_env_log)!r}).write_text("
            "'PRESENT' if 'APPLE_APP_SPECIFIC_PASSWORD' in os.environ else 'ABSENT', encoding='utf-8')\n"
            "if os.environ.get('FAKE_FAIL_BEFORE_PROMPT') == '1':\n"
            "    sys.stderr.write('simulated error\\n')\n"
            "    raise SystemExit(7)\n"
            "if os.environ.get('FAKE_NOISY_PRELUDE') == '1':\n"
            "    sys.stdout.write(('noise-line-0123456789\\n') * 2048)\n"
            "    sys.stdout.flush()\n"
            "sys.stdout.write('App-specific ' + 'password' + ': ')\n"
            "sys.stdout.flush()\n"
            "entered = sys.stdin.readline().rstrip('\\r\\n')\n"
            f"Path({str(secret_log)!r}).write_text(entered, encoding='utf-8')\n"
            "sys.stdout.write('Echoed: ' + entered + '\\nCredentials saved.\\n')\n"
            "sys.stdout.flush()\n",
            encoding="utf-8",
        )

        def make_fake_popen(script: Path, extra_env: dict[str, str] | None = None):
            def _popen(cmd, **kwargs):
                child_env = dict(kwargs.pop("env", os.environ))
                if extra_env:
                    child_env.update(extra_env)
                # Preserve the real arguments passed after `notarytool store-credentials`
                # so argv assertions test the exact production command list.
                # Test seam invokes local temp fixture via /usr/bin/env python3.
                return subprocess.Popen(  # nosec B603
                    ["/usr/bin/env", "python3", str(script), *cmd],
                    env=child_env,
                    **kwargs,
                )
            return _popen

        # 1. --password-stdin mode (preferred workflow path): no env var, delivers over PTY, redacts output.
        old_env = os.environ.pop("APPLE_APP_SPECIFIC_PASSWORD", None)
        try:
            args_stdin = mod.parse_args([
                "--password-stdin",
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
            ])
            captured_out = io.StringIO()
            captured_err = io.StringIO()
            with contextlib.redirect_stdout(captured_out), contextlib.redirect_stderr(captured_err):
                rc = mod.run_store_credentials(
                    args_stdin,
                    stdin_stream=io.StringIO(test_value + "\n"),
                    _popen=make_fake_popen(fake_tool, {"FAKE_NOISY_PRELUDE": "1"}),
                )
            report(rc == 0, "store-notary-credentials.py succeeds via --password-stdin even with >40KB prelude", f"rc={rc}")
            report(
                "[REDACTED]" in captured_out.getvalue()
                and test_value not in captured_out.getvalue()
                and test_value not in captured_err.getvalue(),
                "store-notary-credentials.py redacts echoed credential in stdout and never leaks to stderr",
            )
            recorded_argv = argv_log.read_text(encoding="utf-8") if argv_log.exists() else ""
            report(
                test_value not in recorded_argv and "--password" not in recorded_argv and "/usr/bin/xcrun" in recorded_argv,
                "store-notary-credentials.py targets /usr/bin/xcrun and never passes password on child argv",
            )
            recorded_value = secret_log.read_text(encoding="utf-8") if secret_log.exists() else ""
            report(recorded_value == test_value, "store-notary-credentials.py delivers stdin credential over PTY")
            report(
                child_env_log.read_text(encoding="utf-8") == "ABSENT",
                "store-notary-credentials.py never leaks secret into child environment",
            )

            # 2. Environment fallback immediately pops APPLE_APP_SPECIFIC_PASSWORD from helper os.environ.
            secret_log.unlink(missing_ok=True)
            os.environ["APPLE_APP_SPECIFIC_PASSWORD"] = test_value
            args_env = mod.parse_args([
                "--profile", "pathchanger-notary",
                "--apple-id", "release@example.com",
                "--team-id", "TEAM123456",
                "--keychain", str(tmp_path / "signing.keychain-db"),
            ])
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc_env = mod.run_store_credentials(args_env, _popen=make_fake_popen(fake_tool))
            report(rc_env == 0, "store-notary-credentials.py env fallback succeeds", f"rc={rc_env}")
            report(
                "APPLE_APP_SPECIFIC_PASSWORD" not in os.environ,
                "store-notary-credentials.py immediately pops APPLE_APP_SPECIFIC_PASSWORD from its own os.environ",
            )
            report(
                (secret_log.read_text(encoding="utf-8") if secret_log.exists() else "") == test_value,
                "store-notary-credentials.py env fallback delivers credential over PTY",
            )

            # 3. Missing secret fails closed without invoking child (verified via injected _popen and real CLI).
            spawned = False

            def _fail_if_spawned(cmd, **kwargs):
                nonlocal spawned
                spawned = True
                raise AssertionError(f"unexpected child spawn: {cmd}")

            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc_missing = mod.run_store_credentials(
                    args_stdin,
                    stdin_stream=io.StringIO(""),
                    _popen=_fail_if_spawned,
                )
            report(
                rc_missing != 0 and not spawned,
                "store-notary-credentials.py fails closed without invoking child when stdin is empty",
            )
            env_no_secret = {k: v for k, v in os.environ.items() if k != "APPLE_APP_SPECIFIC_PASSWORD"}
            # Fixed /usr/bin/env python3 invoking tracked helper.
            missing = subprocess.run(  # nosec B603
                [
                    "/usr/bin/env", "python3", str(helper),
                    "--password-stdin",
                    "--profile", "pathchanger-notary",
                    "--apple-id", "release@example.com",
                    "--team-id", "TEAM123456",
                    "--keychain", str(tmp_path / "signing.keychain-db"),
                ],
                input="",
                env=env_no_secret,
                capture_output=True,
                text=True,
                timeout=15,
            )
            report(
                missing.returncode != 0,
                "store-notary-credentials.py CLI exits non-zero when --password-stdin receives empty input",
            )

            # 4. Propagates child non-zero exit code.
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc_fail = mod.run_store_credentials(
                    args_stdin,
                    stdin_stream=io.StringIO(test_value + "\n"),
                    _popen=make_fake_popen(fake_tool, {"FAKE_FAIL_BEFORE_PROMPT": "1"}),
                )
            report(rc_fail == 7, "store-notary-credentials.py propagates child exit code", f"got {rc_fail}")

            # 5. Bounded prompt buffer constant exists and stays <= 8192 bytes.
            max_win = getattr(mod, "MAX_PROMPT_WINDOW", None)
            report(
                isinstance(max_win, int) and 256 <= max_win <= 8192,
                "store-notary-credentials.py bounds collected prompt window to O(1) memory",
                f"MAX_PROMPT_WINDOW={max_win!r}",
            )

            # 6. Real macOS getpass(3) test (/dev/tty + TCSAFLUSH): emit a pre-prompt timestamped line
            # containing the word "password" before invoking libc.getpass(), while running inside a
            # parent that itself has a controlling TTY.
            getpass_log = tmp_path / "getpass-received.txt"
            fake_getpass = tmp_path / "fake-getpass-notarytool.py"
            fake_getpass.write_text(
                "import ctypes, sys, time\n"
                "from pathlib import Path\n"
                "sys.stdout.write('12:00:00 Switching prompts to app-specific ' + 'password' + ' credentials.\\n')\n"
                "sys.stdout.flush()\n"
                "time.sleep(0.15)\n"
                "libc = ctypes.CDLL(None)\n"
                "libc.getpass.argtypes = [ctypes.c_char_p]\n"
                "libc.getpass.restype = ctypes.c_char_p\n"
                "prompt = ('App-specific ' + 'password' + ' for release@example.com: ').encode('utf-8')\n"
                "entered = libc.getpass(prompt).decode('utf-8')\n"
                f"Path({str(getpass_log)!r}).write_text(entered, encoding='utf-8')\n"
                "sys.stdout.write('Credentials saved.\\n')\n"
                "sys.stdout.flush()\n",
                encoding="utf-8",
            )
            ctty_driver = tmp_path / "run-in-ctty.py"
            ctty_driver.write_text(
                "import fcntl, importlib.util, io, os, pty, select, subprocess, sys, termios\n"
                "helper_path, fake_script, secret_file = sys.argv[1], sys.argv[2], sys.argv[3]\n"
                "if os.environ.get('IN_CTTY_CHILD') == '1':\n"
                "    secret = open(secret_file, encoding='utf-8').read()\n"
                "    spec = importlib.util.spec_from_file_location('snc', helper_path)\n"
                "    mod = importlib.util.module_from_spec(spec)\n"
                "    spec.loader.exec_module(mod)\n"
                "    args = mod.parse_args([\n"
                "        '--password-stdin', '--timeout', '3',\n"
                "        '--profile', 'pathchanger-notary', '--apple-id', 'release@example.com',\n"
                "        '--team-id', 'TEAM123456', '--keychain', '/tmp/signing.keychain-db',\n"
                "    ])\n"
                "    def _popen(cmd, **kw):\n"
                "        return subprocess.Popen(['/usr/bin/env', 'python3', fake_script, *cmd], **kw)\n"
                "    raise SystemExit(mod.run_store_credentials(args, stdin_stream=io.StringIO(secret + '\\n'), _popen=_popen))\n"
                "m, s = pty.openpty()\n"
                "def attach():\n"
                "    os.setsid()\n"
                "    fcntl.ioctl(0, termios.TIOCSCTTY, 0)\n"
                "child_env = dict(os.environ, IN_CTTY_CHILD='1')\n"
                "child_env.pop('APPLE_APP_SPECIFIC_PASSWORD', None)\n"
                "p = subprocess.Popen(['/usr/bin/env', 'python3', __file__, helper_path, fake_script, secret_file],\n"
                "    stdin=s, stdout=s, stderr=s, env=child_env, preexec_fn=attach, close_fds=True)\n"
                "os.close(s)\n"
                "out = bytearray()\n"
                "while True:\n"
                "    r, _, _ = select.select([m], [], [], 0.2)\n"
                "    if r:\n"
                "        try:\n"
                "            c = os.read(m, 4096)\n"
                "        except OSError:\n"
                "            break\n"
                "        if not c:\n"
                "            break\n"
                "        out.extend(c)\n"
                "    elif p.poll() is not None:\n"
                "        break\n"
                "os.close(m)\n"
                "sys.stdout.write(out.decode('utf-8', errors='replace'))\n"
                "raise SystemExit(p.wait())\n",
                encoding="utf-8",
            )
            secret_input_file = tmp_path / "secret.in"
            secret_input_file.write_text(test_value, encoding="utf-8")
            # Fixed /usr/bin/env python3 invoking local temp ctty harness.
            gp_proc = subprocess.run(  # nosec B603
                ["/usr/bin/env", "python3", str(ctty_driver), str(helper), str(fake_getpass), str(secret_input_file)],
                env=env_no_secret,
                capture_output=True,
                text=True,
                timeout=15,
            )
            report(
                gp_proc.returncode == 0,
                "store-notary-credentials.py succeeds with macOS getpass(3) (/dev/tty + pre-prompt log line)",
                f"rc={gp_proc.returncode} out={gp_proc.stdout.strip()!r} err={gp_proc.stderr.strip()!r}",
            )
            gp_received = getpass_log.read_text(encoding="utf-8") if getpass_log.exists() else ""
            report(
                gp_received == test_value,
                "store-notary-credentials.py delivers credential to getpass(3) without TCSAFLUSH wipe",
            )
            report(
                test_value not in gp_proc.stdout and test_value not in gp_proc.stderr,
                "store-notary-credentials.py never leaks credential to parent TTY under getpass(3)",
            )
        finally:
            if old_env is not None:
                os.environ["APPLE_APP_SPECIFIC_PASSWORD"] = old_env


def main() -> int:
    for section in (check_build_app_bundle, check_release_workflows, check_store_notary_credentials_helper):
        try:
            section()
        except Exception as error:
            report(False, f"{section.__name__} crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
