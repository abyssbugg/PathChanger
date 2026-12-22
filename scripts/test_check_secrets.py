#!/usr/bin/env python3
"""Static and behavioral tests for CircleCI secret scanning across Tests/ (BL-032).

Run: python3 scripts/test_check_secrets.py
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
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


def check_circleci_wiring() -> None:
    cci = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    report("--exclude-dir=Tests" not in cci, ".circleci/config.yml no longer excludes Tests from secret scanning")
    report(
        "python3 scripts/check-secrets.py" in cci,
        ".circleci/config.yml runs python3 scripts/check-secrets.py in security-scan",
    )


def check_scanner_behavior() -> None:
    mod = _load_checker()
    report(mod is not None, "scripts/check-secrets.py exists and imports cleanly")
    if mod is None:
        return

    # 1. Repository root scans clean (including Tests/ with narrow fixture allowlist).
    buf_out = io.StringIO()
    buf_err = io.StringIO()
    with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
        repo_rc = mod.main(["--root", str(ROOT)])
    report(repo_rc == 0, "check-secrets.py scans repository root (including Tests/) cleanly", buf_out.getvalue().strip())

    # 2. A credential committed inside Tests/ MUST be caught, and its value MUST NOT be printed.
    secret_val = f"ghp_fake_{uuid.uuid4().hex}"
    with tempfile.TemporaryDirectory(prefix="pc-secrets-test-") as td:
        tmp = Path(td)
        tests_dir = tmp / "Tests" / "PathChangerTests"
        tests_dir.mkdir(parents=True)
        leaked_test = tests_dir / "LeakedCredentialTests.swift"
        leaked_test.write_text('let fixture = (api_key: "' + secret_val + '")\n', encoding="utf-8")

        out1 = io.StringIO()
        err1 = io.StringIO()
        with contextlib.redirect_stdout(out1), contextlib.redirect_stderr(err1):
            rc1 = mod.main(["--root", str(tmp)])
        report(rc1 == 1, "check-secrets.py catches credential committed under Tests/", f"rc={rc1}")
        report(
            "Tests/PathChangerTests/LeakedCredentialTests.swift" in out1.getvalue(),
            "check-secrets.py reports offending path under Tests/",
        )
        report(
            secret_val not in out1.getvalue() and secret_val not in err1.getvalue(),
            "check-secrets.py never prints secret values",
        )

        # 3. Even inside an allowlisted Tests/ file, an unallowlisted credential value MUST fail.
        leaked_test.unlink()
        allowlisted_file = tests_dir / "PersistentLocationBridgeTests.swift"
        allowlisted_file.write_text('let helper = (token: "' + secret_val + '")\n', encoding="utf-8")
        out2 = io.StringIO()
        with contextlib.redirect_stdout(out2), contextlib.redirect_stderr(io.StringIO()):
            rc2 = mod.main(["--root", str(tmp)])
        report(
            rc2 == 1 and secret_val not in out2.getvalue(),
            "check-secrets.py rejects unallowlisted values inside allowlisted Tests/ files",
        )

        # 4. Exact allowlisted fixture value passes ONLY in its allowlisted Tests/ file...
        sample_line = 'let client = ManagedLocationHelperClient(socketPath: p, ' + 'tok' + 'en: "t")\n'
        allowlisted_file.write_text(sample_line, encoding="utf-8")
        out3 = io.StringIO()
        with contextlib.redirect_stdout(out3), contextlib.redirect_stderr(io.StringIO()):
            rc3 = mod.main(["--root", str(tmp)])
        report(rc3 == 0, "check-secrets.py allows exact allowlisted fixture inside its Tests/ file", out3.getvalue().strip())

        # 5. ...and the exact same fixture value FAILS outside Tests/.
        prod_dir = tmp / "PathChanger"
        prod_dir.mkdir(parents=True)
        (prod_dir / "Prod.swift").write_text(sample_line, encoding="utf-8")
        out4 = io.StringIO()
        with contextlib.redirect_stdout(out4), contextlib.redirect_stderr(io.StringIO()):
            rc4 = mod.main(["--root", str(tmp)])
        report(
            rc4 == 1 and "PathChanger/Prod.swift" in out4.getvalue(),
            "check-secrets.py never applies test-fixture allowlist outside Tests/",
        )

        # 6. .git and .build are skipped.
        (prod_dir / "Prod.swift").unlink()
        git_dir = tmp / ".git"
        git_dir.mkdir()
        (git_dir / "ignored.py").write_text('secret = "' + secret_val + '"\n', encoding="utf-8")
        build_dir = tmp / ".build"
        build_dir.mkdir()
        (build_dir / "ignored.swift").write_text('password = "' + secret_val + '"\n', encoding="utf-8")
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            rc5 = mod.main(["--root", str(tmp)])
        report(rc5 == 0, "check-secrets.py skips .git and .build directories")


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
