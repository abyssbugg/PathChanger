#!/usr/bin/env python3
"""Static and behavioral tests for CircleCI secret scanning across Tests/ (BL-032).

Run: python3 scripts/test_check_secrets.py
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import re
import stat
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


def _load_checker():
    script = ROOT / "scripts" / "check-secrets.py"
    if not script.is_file():
        return None
    spec = importlib.util.spec_from_file_location("check_secrets", script)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _run_scan(mod, root: Path) -> tuple[int, str, str]:
    out = io.StringIO()
    err = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = mod.main(["--root", str(root)])
    return rc, out.getvalue(), err.getvalue()


def check_circleci_wiring() -> None:
    raw = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    cci = "\n".join(line for line in raw.splitlines() if not line.lstrip().startswith("#"))
    report("--exclude-dir=Tests" not in cci, ".circleci/config.yml no longer excludes Tests from secret scanning")
    sec_job = re.search(r"(?ms)^  security-scan:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|^workflows:|\Z)", cci)
    report(
        bool(sec_job) and "python3 scripts/check-secrets.py" in sec_job.group(1),
        ".circleci/config.yml runs python3 scripts/check-secrets.py inside the security-scan job",
    )


def check_repo_and_allowlist(mod) -> None:
    rc, out, _ = _run_scan(mod, ROOT)
    report(rc == 0, "check-secrets.py scans repository root (including Tests/) cleanly", out.strip())

    secret_val = f"ghp_fake_{uuid.uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="pc-secrets-test-") as td:
        tmp = Path(td)
        tests_dir = tmp / "Tests" / "PathChangerTests"
        tests_dir.mkdir(parents=True)
        leaked_test = tests_dir / "LeakedCredentialTests.swift"
        leaked_test.write_text('let fixture = (' + 'api_' + 'key: "' + secret_val + '")\n', encoding="utf-8")

        rc1, out1, err1 = _run_scan(mod, tmp)
        report(rc1 == 1, "check-secrets.py catches credential committed under Tests/", f"rc={rc1}")
        report(
            "Tests/PathChangerTests/LeakedCredentialTests.swift" in out1,
            "check-secrets.py reports offending path under Tests/",
        )
        report(
            secret_val not in out1 and secret_val not in err1,
            "check-secrets.py never prints secret values",
        )

        # Even inside an allowlisted Tests/ file, an unallowlisted value MUST fail.
        leaked_test.unlink()
        allowlisted_file = tests_dir / "PersistentLocationBridgeTests.swift"
        allowlisted_file.write_text('let helper = (' + 'tok' + 'en: "' + secret_val + '")\n', encoding="utf-8")
        rc2, out2, _ = _run_scan(mod, tmp)
        report(
            rc2 == 1 and secret_val not in out2,
            "check-secrets.py rejects unallowlisted values inside allowlisted Tests/ files",
        )

        # Same-line allowlisted + unallowlisted credential MUST still fail.
        sample_line = 'let client = ManagedLocationHelperClient(socketPath: p, ' + 'tok' + 'en: "t")'
        allowlisted_file.write_text(
            sample_line + ' // ' + 'sec' + 'ret = "' + secret_val + '"\n',
            encoding="utf-8",
        )
        rc_mixed, out_mixed, _ = _run_scan(mod, tmp)
        report(
            rc_mixed == 1 and secret_val not in out_mixed,
            "check-secrets.py catches an unallowlisted secret on the same line as an allowlisted fixture",
        )

        # Carriage-return / vertical-tab separators and opposite inner quotes (both directions) MUST be caught.
        allowlisted_file.write_text(
            'let x = (' + 'pass' + 'word\r=\v"it\'s-' + secret_val + '")\n',
            encoding="utf-8",
        )
        rc_ws, out_ws, _ = _run_scan(mod, tmp)
        report(
            rc_ws == 1 and secret_val not in out_ws,
            "check-secrets.py catches CR/VT separators and apostrophe inside double-quoted value",
        )
        allowlisted_file.write_text(
            "let y = (" + "sec" + "ret = 'say \"hi\"-" + secret_val + "')\n",
            encoding="utf-8",
        )
        rc_sq, out_sq, _ = _run_scan(mod, tmp)
        report(
            rc_sq == 1 and secret_val not in out_sq,
            "check-secrets.py catches double quote inside single-quoted value",
        )

        # Exact allowlisted fixture passes ONLY in its allowlisted Tests/ file...
        allowlisted_file.write_text(sample_line + "\n", encoding="utf-8")
        rc3, out3, _ = _run_scan(mod, tmp)
        report(rc3 == 0, "check-secrets.py allows exact allowlisted fixture inside its Tests/ file", out3.strip())

        # ...and the exact same fixture FAILS outside Tests/.
        prod_dir = tmp / "PathChanger"
        prod_dir.mkdir(parents=True)
        (prod_dir / "Prod.swift").write_text(sample_line + "\n", encoding="utf-8")
        rc4, out4, _ = _run_scan(mod, tmp)
        report(
            rc4 == 1 and "PathChanger/Prod.swift" in out4,
            "check-secrets.py never applies test-fixture allowlist outside Tests/",
        )


def check_exclusions_symlinks_and_fail_closed(mod) -> None:
    secret_val = f"ghp_fake_{uuid.uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="pc-secrets-edge-") as td:
        tmp = Path(td)
        # 1. .git and .build skipped; file/dir/broken symlinks skipped cleanly.
        for skipped in (".git", ".build"):
            d = tmp / skipped
            d.mkdir()
            (d / "ignored.py").write_text('sec' + 'ret = "' + secret_val + '"\n', encoding="utf-8")
        outside = Path(tempfile.mkdtemp(prefix="pc-secrets-outside-"))
        try:
            outside_file = outside / "external.swift"
            outside_file.write_text('api_' + 'key = "' + secret_val + '"\n', encoding="utf-8")
            (tmp / "link-file.swift").symlink_to(outside_file)
            (tmp / "link-dir").symlink_to(outside)
            (tmp / "broken-link.swift").symlink_to(outside / "does-not-exist.swift")
            rc_sym, out_sym, err_sym = _run_scan(mod, tmp)
            report(
                rc_sym == 0,
                "check-secrets.py skips .git, .build, and file/dir/broken symlinks without failing",
                f"rc={rc_sym} out={out_sym!r} err={err_sym!r}",
            )
        finally:
            for item in outside.iterdir():
                item.unlink(missing_ok=True)
            outside.rmdir()

        # 2. Nonexistent or non-directory --root fails closed with exit 2.
        rc_missing, _, err_missing = _run_scan(mod, tmp / "no-such-dir")
        report(
            rc_missing == 2 and str(tmp) not in err_missing,
            "check-secrets.py exits 2 on nonexistent --root without leaking host path",
            f"rc={rc_missing} err={err_missing!r}",
        )
        regular_root = tmp / "not-a-dir.swift"
        regular_root.write_text("// ok\n", encoding="utf-8")
        rc_file_root, _, err_file_root = _run_scan(mod, regular_root)
        report(
            rc_file_root == 2 and str(tmp) not in err_file_root,
            "check-secrets.py exits 2 on non-directory --root without leaking host path",
            f"rc={rc_file_root} err={err_file_root!r}",
        )
        regular_root.unlink()

        # 3. Unreadable regular file fails closed with exit 2 and no absolute host path leak.
        unreadable_file = tmp / "Locked.swift"
        unreadable_file.write_text('api_' + 'key = "' + secret_val + '"\n', encoding="utf-8")
        unreadable_file.chmod(0)
        try:
            rc_unreadable, _, err_unreadable = _run_scan(mod, tmp)
            report(
                rc_unreadable == 2 and "Locked.swift" in err_unreadable and str(tmp) not in err_unreadable,
                "check-secrets.py exits 2 on unreadable file without leaking absolute host path",
                f"rc={rc_unreadable} err={err_unreadable!r}",
            )
        finally:
            unreadable_file.chmod(stat.S_IRUSR | stat.S_IWUSR)
            unreadable_file.unlink()

        # 4. Unreadable directory fails closed with exit 2 (never silently skipped by os.walk).
        locked_dir = tmp / "Tests" / "LockedDir"
        locked_dir.mkdir(parents=True)
        (locked_dir / "Secret.swift").write_text('api_' + 'key = "' + secret_val + '"\n', encoding="utf-8")
        locked_dir.chmod(0)
        try:
            rc_dir, _, err_dir = _run_scan(mod, tmp)
            report(
                rc_dir == 2 and "Tests/LockedDir" in err_dir and str(tmp) not in err_dir,
                "check-secrets.py exits 2 on unreadable directory without leaking absolute host path",
                f"rc={rc_dir} err={err_dir!r}",
            )
        finally:
            locked_dir.chmod(stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)


def check_scanner_behavior() -> None:
    mod = _load_checker()
    report(mod is not None, "scripts/check-secrets.py exists and imports cleanly")
    if mod is None:
        return
    check_repo_and_allowlist(mod)
    check_exclusions_symlinks_and_fail_closed(mod)


def main() -> int:
    for section in (check_circleci_wiring, check_scanner_behavior):
        try:
            section()
        except Exception as error:
            report(False, f"{section.__name__} crashed: {error!r}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
