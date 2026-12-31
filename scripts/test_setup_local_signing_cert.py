#!/usr/bin/env python3
"""Static and behavioral contract tests for scripts/setup-local-signing-cert.sh.

Run: python3 scripts/test_setup_local_signing_cert.py

Verifies that the owner-only anonymous local self-signed Code Signing cert helper:
  * Exists, is executable, passes bash -n, enables set -euo pipefail and umask 077.
  * Pins /usr/bin/openssl (macOS LibreSSL) for native Keychain PKCS#12 compatibility.
  * Locks to the fixed non-identifying CN="PathChanger Local Signing" (rejecting
    caller-supplied --cn so personal names can never enter certs or public banners),
    5475 days (~15 years, bounded 365..7300), RSA-4096, strictly CN=<CN>, CA:FALSE,
    digitalSignature, and extendedKeyUsage=critical,codeSigning.
  * Serializes concurrent live runs with a kernel-atomic fcntl.flock lock and validates
    inherited FD ownership.
  * Never passes -P (argv passphrase) or -A (allow-any-app) to security import;
    restricts key access strictly via -T /usr/bin/codesign and trusts only -p codeSign.
  * Publishes .p12 atomically via a 0600 staged file ONLY AFTER Keychain import, trust,
    and Step 6 verification succeed, and rolls back partial keychain imports via
    `security delete-identity -Z` on failure so setup stays retry-safe.
  * Counts matching identities accurately (deduplicated by SHA-1, no pipeline env bug)
    across both precheck (`all`) and Step 6 (`valid`).
  * Refuses both --output and TMPDIR inside any git repo/worktree (case-insensitive APFS
    when applicable, relative, symlink, dangling symlink) and refuses symlinks/dirs.
  * Runs --dry-run end-to-end with real /usr/bin/openssl without touching Keychain.
  * Is listed in CLAUDE.md §10 prohibited scripts and never invoked by any CI workflow.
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
    report('FIXED_CN="PathChanger Local Signing"' in code and "--cn)" not in code, 'locks to fixed non-identifying CN "PathChanger Local Signing" (no --cn override)')
    report("DEFAULT_DAYS=5475" in code and "MAX_DAYS=7300" in code, "defaults validity to 5475 days and bounds max to 7300 days")
    report("rsa:4096" in code, "generates RSA-4096 private key")
    report("basicConstraints = critical, CA:FALSE" in raw, "sets basicConstraints = critical, CA:FALSE")
    report("keyUsage = critical, digitalSignature" in raw, "sets keyUsage = critical, digitalSignature")
    report("extendedKeyUsage = critical, codeSigning" in raw, "sets extendedKeyUsage = critical, codeSigning")
    report(
        "-nameopt RFC2253" in code
        and "no_subject,no_issuer" in code
        and 'printf \'%s\\n\' "$CERT_EXTS" | grep -iE' in code,
        "verifies Subject/Issuer with RFC2253 and scans only CERT_EMAIL/CERT_EXTS (not subject text)",
    )
    report(
        "fcntl.flock" in code
        and "LOCK_EX | fcntl.LOCK_NB" in code
        and "PATHCHANGER_CERT_SETUP_LOCK_FD" in code
        and "os.O_NOFOLLOW" in code
        and "os.lstat(lock_file)" in code,
        "serializes concurrent live setup runs with O_NOFOLLOW + atomic fcntl.flock and inherited FD verification",
    )
    report(
        'security delete-identity -Z "$IMPORTED_SHA1"' in code and "SETUP_COMPLETE=1" in code,
        "rolls back incomplete keychain import via security delete-identity -Z on failure",
    )

    arm_rollback_pos = code.find('IMPORTED_SHA1="$CERT_SHA1_HEX"')
    import_pos = code.find("security import")
    trust_pos = code.find("security add-trusted-cert")
    verify_pos = code.find('count_matching_identities "$CN" valid')
    publish_pos = code.find('mv -f "$STAGED_P12" "$OUTPUT_P12"')
    report(
        0 <= arm_rollback_pos < import_pos < trust_pos < verify_pos < publish_pos,
        "arms IMPORTED_SHA1 rollback before security import and publishes .p12 strictly after import/trust/verify",
        f"positions={(arm_rollback_pos, import_pos, trust_pos, verify_pos, publish_pos)}",
    )
    report(
        'TARGET="$CN" security ' not in code,
        "does not pass TARGET env var only to security in a pipeline ahead of awk",
    )
    report(
        "~/Applications" in raw and "dist/PathChanger.app" in raw and "one-time migration" in raw.lower(),
        "Next steps document /Applications permission fallback and one-time Sparkle signer migration",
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

    # 0. Unit test count_matching_identities helper directly (guards against pipeline env-scoping & double-counting).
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
                ("PathChanger Local Signing", "all", "2", "counts unique untrusted + valid duplicates without double-counting sections"),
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

        # 1. --help exits 0 cleanly; --cn is rejected (fixed non-identifying CN).
        help_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--help"],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            help_res.returncode == 0 and "--dry-run" in help_res.stdout and "--days" in help_res.stdout,
            "--help prints usage including --dry-run and --days and exits 0",
            f"rc={help_res.returncode}",
        )
        cn_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run", "--cn", "Custom Real Name"],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            cn_res.returncode != 0 and "unknown argument" in cn_res.stderr,
            "rejects caller-supplied --cn override (enforces fixed non-identifying CN)",
            f"rc={cn_res.returncode} err={cn_res.stderr.strip()!r}",
        )

        # 2. Invalid --days values fail closed (too low, too high, non-numeric).
        for bad_days in ("", "0", "-5", "30", "364", "7301", "999999999", "abc"):
            res = subprocess.run(  # nosec B603
                ["/bin/bash", str(SCRIPT), "--dry-run", "--days", bad_days],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            report(res.returncode != 0, f"rejects invalid --days={bad_days!r}", f"rc={res.returncode}")

        # 3. Output paths and TMPDIR inside git repo fail closed.
        link_to_repo_dir = tmp_path / "repo-link"
        link_to_repo_dir.symlink_to(ROOT)
        dangling_repo_link = tmp_path / "dangling-repo.p12"
        dangling_repo_link.symlink_to(ROOT / "nonexistent-subdir" / "leak.p12")
        external_symlink = tmp_path / "ext-link.p12"
        external_symlink.symlink_to(tmp_path / "real-target.p12")
        existing_dir = tmp_path / "existing-dir"
        existing_dir.mkdir()

        repo_paths = [
            (str(ROOT / "leak.p12"), None, "absolute path inside repository", "inside the git repository"),
            ("./leak.p12", str(ROOT), "relative path inside repository", "inside the git repository"),
            (str(link_to_repo_dir / "nested-new" / "leak.p12"), None, "symlink into repository with nonexistent child dir", "inside the git repository"),
            (str(dangling_repo_link), None, "dangling symlink pointing into repository", "inside the git repository"),
            (str(external_symlink), None, "external symlink --output target", "symlink"),
            (str(existing_dir), None, "existing directory --output target", "directory"),
        ]
        # Only assert swapped-case APFS alias when the host filesystem actually treats it as the same directory.
        alt_case_root = ROOT.parent / ROOT.name.swapcase()
        if alt_case_root.exists() and os.path.samefile(alt_case_root, ROOT):
            repo_paths.append(
                (str(alt_case_root / "leak.p12"), None, "case-altered APFS path inside repository", "inside the git repository")
            )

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

        # TMPDIR pointing inside git repository must also be rejected (prevents private.key.pem in worktree).
        tmpdir_repo_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run"],
            env=dict(base_env, TMPDIR=str(ROOT)),
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            tmpdir_repo_res.returncode != 0 and "inside the git repository" in tmpdir_repo_res.stderr,
            "refuses TMPDIR pointing inside git repository (protects private.key.pem)",
            f"rc={tmpdir_repo_res.returncode} err={tmpdir_repo_res.stderr.strip()!r}",
        )

        # 4. Concurrent live setup lock rejects competing process even with spoofed PATHCHANGER_CERT_SETUP_LOCK_FD.
        lock_dir = tmp_path / ".local" / "state" / "pathchanger"
        lock_dir.mkdir(parents=True, exist_ok=True)
        lock_file = lock_dir / "local-cert-setup.lock"
        lock_fd = os.open(lock_file, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.ftruncate(lock_fd, 0)
            os.write(lock_fd, b"888888\n")
            for spoof_val in ("", "1", "99"):
                lock_env = dict(base_env)
                if spoof_val:
                    lock_env["PATHCHANGER_CERT_SETUP_LOCK_FD"] = spoof_val
                else:
                    lock_env.pop("PATHCHANGER_CERT_SETUP_LOCK_FD", None)
                lock_res = subprocess.run(  # nosec B603
                    ["/bin/bash", str(SCRIPT)],
                    env=lock_env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                report(
                    lock_res.returncode != 0 and "already running (PID 888888)" in lock_res.stderr,
                    f"setup lock rejects concurrent run with PATHCHANGER_CERT_SETUP_LOCK_FD={spoof_val!r}",
                    f"rc={lock_res.returncode} err={lock_res.stderr.strip()!r}",
                )
        finally:
            os.close(lock_fd)

        # 4b. Symlinked lockfile must fail closed via O_NOFOLLOW without modifying the target file.
        victim_file = tmp_path / "lock-victim.txt"
        victim_file.write_text("do-not-corrupt\n", encoding="utf-8")
        lock_file.unlink()
        lock_file.symlink_to(victim_file)
        sym_lock_res = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT)],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        report(
            sym_lock_res.returncode != 0
            and "cannot be opened safely" in sym_lock_res.stderr
            and victim_file.read_text(encoding="utf-8") == "do-not-corrupt\n",
            "refuses symlinked local-cert-setup.lock via O_NOFOLLOW without corrupting symlink target",
            f"rc={sym_lock_res.returncode} err={sym_lock_res.stderr.strip()!r} victim={victim_file.read_text(encoding='utf-8')!r}",
        )
        lock_file.unlink()

        # 5. End-to-end --dry-run with real /usr/bin/openssl.
        dry = subprocess.run(  # nosec B603
            ["/bin/bash", str(SCRIPT), "--dry-run", "--days", "3650"],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        out = dry.stdout
        ok = (
            dry.returncode == 0
            and "CN=PathChanger Local Signing" in out
            and "Code Signing" in out
            and "CA:FALSE" in out
            and "Digital Signature" in out
            and "@" not in out
            and "emailAddress" not in out
            and "DRY-RUN" in out
        )
        report(
            ok,
            "--dry-run generates verified anonymous self-signed Code Signing cert (CN='PathChanger Local Signing')",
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
