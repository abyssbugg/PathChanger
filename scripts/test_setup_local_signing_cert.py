#!/usr/bin/env python3
"""Static and behavioral contract tests for scripts/setup-local-signing-cert.sh.

Run: python3 scripts/test_setup_local_signing_cert.py

Verifies that the owner-only anonymous local self-signed Code Signing cert helper:
  * Exists, is executable, passes bash -n, enables set -euo pipefail and umask 077.
  * Pins /usr/bin/openssl (macOS LibreSSL) for native Keychain PKCS#12 compatibility.
  * Defaults to CN="PathChanger Local Signing", 5475 days (~15 years, max 7300),
    RSA-4096, strictly CN=<CN> with blank email/O/OU/L/ST/C/SAN, CA:FALSE,
    digitalSignature, and extendedKeyUsage=critical,codeSigning.
  * Never passes -P (argv passphrase) or -A (allow-any-app) to security import;
    restricts key access strictly via -T /usr/bin/codesign and trusts only -p codeSign.
  * Counts matching identities accurately (no bash pipeline env-scoping bug) across
    both precheck (`all`, catching untrusted/expired duplicates) and Step 6 (`valid`).
  * Blocks OpenSSL .cnf metacharacters (#, $, ", =, tabs, >64 chars) and case-variant
    Apple prefixes; checks extensions-only output (not spoofable by CN text).
  * Refuses output paths inside any git repo/worktree (case-insensitive APFS, relative,
    symlink, dangling symlink) and refuses writing through symlinks or existing dirs.
  * Writes .p12 atomically via a 0600 staged temp file before mv -f.
  * Runs --dry-run end-to-end with real /usr/bin/openssl without touching Keychain.
  * Is listed in CLAUDE.md §10 prohibited scripts and never invoked by any CI workflow.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess  # nosec B404
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "setup-local-signing-cert.sh"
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
    report(SCRIPT.is_file(), "scripts/setup-local-signing-cert.sh exists")
    if not SCRIPT.is_file():
        return

    mode = SCRIPT.stat().st_mode
    report(bool(mode & stat.S_IXUSR), "scripts/setup-local-signing-cert.sh is executable")

    syntax = subprocess.run(  # nosec B603
        ["/bin/bash", "-n", str(SCRIPT)],
        capture_output=True,
        text=True,
        timeout=10,
    )
    report(syntax.returncode == 0, "scripts/setup-local-signing-cert.sh passes bash -n", syntax.stderr.strip())

    raw = SCRIPT.read_text(encoding="utf-8")
    code = strip_comments(raw)
    joined = re.sub(r"\\[ \t]*\n[ \t]*", " ", code)

    report("set -euo pipefail" in code, "enables set -euo pipefail")
    report("umask 077" in code, "sets umask 077 before creating private keys or .p12 files")
    report("/usr/bin/openssl" in code, "pins /usr/bin/openssl for native macOS PKCS#12 compatibility")
    report('DEFAULT_CN="PathChanger Local Signing"' in code, 'defaults CN to "PathChanger Local Signing"')
    report("DEFAULT_DAYS=5475" in code and "MAX_DAYS=7300" in code, "defaults validity to 5475 days and bounds max to 7300 days")
    report("rsa:4096" in code, "generates RSA-4096 private key")
    report("basicConstraints = critical, CA:FALSE" in raw, "sets basicConstraints = critical, CA:FALSE")
    report("keyUsage = critical, digitalSignature" in raw, "sets keyUsage = critical, digitalSignature")
    report("extendedKeyUsage = critical, codeSigning" in raw, "sets extendedKeyUsage = critical, codeSigning")
    report(
        "-nameopt RFC2253" in code and "no_subject,no_issuer" in code,
        "verifies Subject/Issuer with RFC2253 and parses X509v3 extensions without subject/issuer text",
    )
    report(
        'STAGED_P12="$(mktemp' in code and 'mv -f "$STAGED_P12" "$OUTPUT_P12"' in code,
        "exports .p12 via 0600 staged temp file and atomic mv -f",
    )
    report(
        'TARGET="$CN" security ' not in code,
        "does not pass TARGET env var only to security in a pipeline ahead of awk",
    )

    import_lines = [line for line in joined.splitlines() if "security import" in line]
    report(
        bool(import_lines)
        and all(" -P " not in line and not line.endswith(" -P") for line in import_lines)
        and all(" -A " not in line and not line.endswith(" -A") for line in import_lines)
        and all("-T /usr/bin/codesign" in line for line in import_lines),
        "security import omits -P and -A and restricts key access via -T /usr/bin/codesign",
        "; ".join(import_lines),
    )

    trust_lines = [line for line in joined.splitlines() if "security add-trusted-cert" in line]
    report(
        bool(trust_lines)
        and all("-r trustRoot" in line and "-p codeSign" in line and " -d " not in line for line in trust_lines),
        "security add-trusted-cert uses user trust store with -r trustRoot -p codeSign (no -d system trust)",
        "; ".join(trust_lines),
    )

    # CLAUDE.md §10 prohibition + zero CI invocation.
    claude_md = (ROOT / "CLAUDE.md").read_text(encoding="utf-8")
    report(
        "setup-local-signing-cert.sh" in claude_md,
        "CLAUDE.md §10 central prohibited-scripts list includes setup-local-signing-cert.sh",
    )
    for wf in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
        report(
            "setup-local-signing-cert.sh" not in wf.read_text(encoding="utf-8"),
            f"{wf.name} never invokes setup-local-signing-cert.sh",
        )
    cci = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    report(
        "setup-local-signing-cert.sh" not in cci,
        ".circleci/config.yml never invokes setup-local-signing-cert.sh",
    )


def check_behavioral_guards_and_dry_run() -> None:
    if not SCRIPT.is_file():
        return

    raw = SCRIPT.read_text(encoding="utf-8")

    # 0. Unit test count_matching_identities helper directly (guards against pipeline env-scoping bugs).
    count_fn = re.search(r"(?ms)^count_matching_identities\(\)\s*\{.*?^\}", raw)
    report(bool(count_fn), "defines count_matching_identities() helper")
    if count_fn:
        with tempfile.TemporaryDirectory(prefix="pc-count-id-test-") as tmp:
            tmp_path = Path(tmp)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            fake_sec = fake_bin / "security"
            fake_sec.write_text(
                "#!/bin/bash\n"
                'if [[ "$*" == *"-v"* ]]; then\n'
                '  cat <<\'EOF\'\n'
                '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "PathChanger Local Signing"\n'
                '     1 valid identities found\n'
                'EOF\n'
                'else\n'
                '  cat <<\'EOF\'\n'
                '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "PathChanger Local Signing"\n'
                '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "PathChanger Local Signing" (CSSMERR_TP_NOT_TRUSTED)\n'
                '     2 identities found\n'
                '  Valid identities only\n'
                '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "PathChanger Local Signing"\n'
                '     1 valid identities found\n'
                'EOF\n'
                'fi\n',
                encoding="utf-8",
            )
            fake_sec.chmod(0o755)
            harness = tmp_path / "count_harness.sh"
            harness.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + count_fn.group(0)
                + '\ncount_matching_identities "$1" "$2"\n',
                encoding="utf-8",
            )
            harness.chmod(0o755)
            env = {"PATH": f"{fake_bin}:/usr/bin:/bin", "LC_ALL": "C"}
            for target, mode, expected, label in (
                ("PathChanger Local Signing", "valid", "1", "counts 1 valid identity in Step 6 mode"),
                ("PathChanger Local Signing", "all", "2", "counts untrusted duplicates in precheck 'all' mode"),
                ("Unrelated Cert", "valid", "0", "returns 0 for absent CN"),
            ):
                res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(harness), target, mode],
                    env=env, capture_output=True, text=True, timeout=10,
                )
                report(
                    res.returncode == 0 and res.stdout.strip() == expected,
                    f"count_matching_identities {label}",
                    f"rc={res.returncode} out={res.stdout!r} err={res.stderr!r}",
                )

    with tempfile.TemporaryDirectory(prefix="pc-setup-cert-test-") as tmp_home:
        tmp_path = Path(tmp_home)
        base_env = dict(os.environ, HOME=tmp_home)

        # 1. --help exits 0 cleanly.
        help_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--help"],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            help_res.returncode == 0 and "--dry-run" in help_res.stdout and "--cn" in help_res.stdout,
            "--help prints usage including --dry-run and --cn and exits 0",
            f"rc={help_res.returncode}",
        )

        # 2. Invalid CN values fail closed (including OpenSSL .cnf metacharacters & case variants).
        bad_cns = [
            ("", "empty CN"),
            ("   ", "whitespace-only CN"),
            (" PathChanger", "leading space in CN"),
            ("PathChanger ", "trailing space in CN"),
            ("\tPathChanger", "leading tab in CN"),
            ("PathChanger.", "trailing dot in CN"),
            ("-", "ad-hoc dash CN"),
            ("-LeadingDash", "leading dash in CN"),
            ("owner@example.com", "email address in CN"),
            ("PathChanger/Evil", "slash in CN"),
            ("Foo # Bar", "OpenSSL comment '#' in CN"),
            ("$req::prompt", "OpenSSL variable expansion '$' in CN"),
            ('Foo "Bar"', "double quote in CN"),
            ("Foo=Bar", "equals sign in CN"),
            ("A" * 65, "CN exceeding RFC 5280 64-char limit"),
            ("PathChanger\nEvil", "LF newline in CN"),
            ("PathChanger\rEvil", "CR newline in CN"),
            ("Apple Development: Fake", "Apple Development prefix in CN"),
            ("apple development fake", "lowercase apple development prefix in CN"),
            ("Apple Distribution Fake", "Apple Distribution prefix in CN"),
            ("Developer ID Application: Fake", "Developer ID prefix in CN"),
            ("Mac Developer: Fake", "Mac Developer prefix in CN"),
            ("3rd Party Mac Developer Fake", "3rd Party Mac Developer prefix in CN"),
            ("iPhone Developer: Fake", "iPhone Developer prefix in CN"),
        ]
        for cn, label in bad_cns:
            res = subprocess.run(  # nosec B603
                ["/bin/bash", str(SCRIPT), "--dry-run", "--cn", cn],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            report(res.returncode != 0, f"rejects {label}", f"rc={res.returncode} err={res.stderr.strip()!r}")

        # 3. Invalid --days values fail closed (too low, too high, non-numeric).
        for bad_days in ("", "0", "-5", "30", "364", "7301", "999999999", "abc"):
            res = subprocess.run(  # nosec B603
                ["/bin/bash", str(SCRIPT), "--dry-run", "--days", bad_days],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            report(res.returncode != 0, f"rejects invalid --days={bad_days!r}", f"rc={res.returncode}")

        # 4. Output paths inside git repo fail closed: absolute, relative, different-case (APFS),
        #    symlink into repo (existing dir + nonexistent subdir), dangling symlink into repo,
        #    external symlink, and existing directory.
        link_to_repo_dir = tmp_path / "repo-link"
        link_to_repo_dir.symlink_to(ROOT)
        dangling_repo_link = tmp_path / "dangling-repo.p12"
        dangling_repo_link.symlink_to(ROOT / "nonexistent-subdir" / "leak.p12")
        external_symlink = tmp_path / "ext-link.p12"
        external_symlink.symlink_to(tmp_path / "real-target.p12")
        existing_dir = tmp_path / "existing-dir"
        existing_dir.mkdir()

        # Case-altered path (swap case of final repo dir component) for case-insensitive APFS check.
        alt_case_root = ROOT.parent / ROOT.name.swapcase()
        repo_paths = [
            (str(ROOT / "leak.p12"), None, "absolute path inside repository", "inside the git repository"),
            ("./leak.p12", str(ROOT), "relative path inside repository", "inside the git repository"),
            (str(alt_case_root / "leak.p12"), None, "case-altered APFS path inside repository", "inside the git repository"),
            (str(link_to_repo_dir / "nested-new" / "leak.p12"), None, "symlink into repository with nonexistent child dir", "inside the git repository"),
            (str(dangling_repo_link), None, "dangling symlink pointing into repository", "inside the git repository"),
            (str(external_symlink), None, "external symlink --output target", "symlink"),
            (str(existing_dir), None, "existing directory --output target", "directory"),
        ]
        for out_arg, cwd_arg, label, err_needle in repo_paths:
            res = subprocess.run(  # nosec B603
                ["/bin/bash", str(SCRIPT), "--dry-run", "--output", out_arg],
                cwd=cwd_arg,
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            report(
                res.returncode != 0 and err_needle in res.stderr,
                f"refuses {label}",
                f"rc={res.returncode} err={res.stderr.strip()!r}",
            )

        # 5. End-to-end --dry-run with real /usr/bin/openssl (default CN and synthetic custom CN).
        for args, expected_cn in (
            (["--dry-run"], "PathChanger Local Signing"),
            (["--dry-run", "--cn", "Example Local Signer", "--days", "3650"], "Example Local Signer"),
        ):
            dry = subprocess.run(  # nosec B603
                ["/bin/bash", str(SCRIPT), *args],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            out = dry.stdout
            ok = (
                dry.returncode == 0
                and f"CN={expected_cn}" in out
                and "Code Signing" in out
                and "CA:FALSE" in out
                and "Digital Signature" in out
                and "@" not in out
                and "emailAddress" not in out
                and "DRY-RUN" in out
            )
            report(
                ok,
                f"--dry-run generates verified anonymous self-signed Code Signing cert (CN={expected_cn!r})",
                f"rc={dry.returncode} err={dry.stderr.strip()!r}",
            )

        # Confirm --dry-run wrote zero files into $HOME.
        p12_files = [p for p in tmp_path.rglob("*.p12") if not p.is_symlink()]
        report(not p12_files, "--dry-run writes no .p12 files into $HOME", str(p12_files))


def main() -> int:
    for section in (check_static_contract, check_behavioral_guards_and_dry_run):
        try:
            section()
        except Exception as error:
            report(False, f"{section.__name__} crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
