#!/usr/bin/env python3
"""Tests for scripts/pymobiledevice3_lock.py (P1-2).

Run: python3 scripts/test_pymobiledevice3_lock.py

No network: every PyPI response is a fixture handed to the functions as
``fetch``. Also checks statically that the committed lock, the Swift contract,
the CI lock step and the release architecture step agree with the P1-2 policy
(exact pins with hashes, wheels only, 7-day minimum age, arm64).
"""

from __future__ import annotations

import contextlib
import datetime as dt
import importlib.util
import io
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_SPEC = importlib.util.spec_from_file_location("pymobiledevice3_lock", ROOT / "scripts" / "pymobiledevice3_lock.py")
lock = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(lock)

PASS_COUNT = 0
FAIL_COUNT = 0
NOW = dt.datetime(2026, 11, 30, 12, 0, tzinfo=dt.timezone.utc)
H1, H2, H3, H4 = ("1" * 64), ("2" * 64), ("3" * 64), ("4" * 64)


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL {name} {detail}")


def outcome(function, *args, **kwargs):
    """(True, value) or (False, error text). Any exception other than CheckError is a crash."""
    try:
        return True, function(*args, **kwargs)
    except lock.CheckError as error:
        return False, str(error)
    except Exception as error:  # noqa: BLE001 - a crash must fail the test, not pass it
        return None, f"CRASH {type(error).__name__}: {error}"


def expect_ok(name, result, value=None):
    ok, got = result
    report(ok is True and (value is None or got == value), name, repr(got))


def expect_error(name, result, fragment):
    ok, got = result
    report(ok is False and fragment in got, name, repr(got))


LOCK = (
    "# generated\n"
    "pymobiledevice3==11.49.1 \\\n"
    f"    --hash=sha256:{H1} \\\n"
    f"    --hash=sha256:{H2}\n"
    "    # via -r requirements-location.in\n"
    "cryptography==50.0.2 \\\n"
    f"    --hash=sha256:{H3}\n"
    "pywin32==311 ; sys_platform == 'win32' \\\n"
    f"    --hash=sha256:{H4}\n"
)


def pypi(files):
    """Fixture PyPI: {(name, version): [(filename, sha, yanked)] or int status}."""
    def fetch(url):
        match = re.fullmatch(r"https://pypi\.org/pypi/([^/]+)/([^/]+)/json", url)
        if not match or (match.group(1), match.group(2)) not in files:
            return 404, b""
        entry = files[(match.group(1), match.group(2))]
        if isinstance(entry, int):
            return entry, b""
        if isinstance(entry, Exception):
            raise entry
        return 200, json.dumps({"urls": [
            {"filename": f, "digests": {"sha256": d}, "yanked": y} for f, d, y in entry
        ]}).encode()
    return fetch


def good_files():
    return {
        ("pymobiledevice3", "11.49.1"): [("pymobiledevice3-11.49.1-py3-none-any.whl", H1, False),
                                         ("pymobiledevice3-11.49.1.tar.gz", H2, False)],
        ("cryptography", "50.0.2"): [("cryptography-50.0.2-cp311-abi3-macosx_10_9_universal2.whl", H3, False)],
        ("pywin32", "311"): [("pywin32-311-cp313-cp313-win_amd64.whl", H4, False)],
    }


def verify(text=LOCK, files=None, allowed=frozenset()):
    return outcome(lock.verify_pypi, text, ["macosx_14_0_arm64"], set(allowed), pypi(files or good_files()))


def releases_fixture(entries):
    data = {"releases": {v: [{"upload_time_iso_8601": t, "yanked": y}] for v, t, y in entries}}
    return lambda url: (200, json.dumps(data).encode()) if url == "https://pypi.org/pypi/pymobiledevice3/json" else (404, b"")


RELEASES = releases_fixture([
    ("11.49.1", "2026-10-30T10:00:00Z", False),
    ("11.62.0", "2026-11-20T10:00:00Z", False),
    ("11.63.1", "2026-11-23T11:00:00Z", False),   # 7 days + 1 h old
    ("11.64.0", "2026-11-27T10:00:00Z", False),   # 3 days old
    ("11.70.0rc1", "2026-11-01T10:00:00Z", False),  # prerelease
    ("11.63.5", "2026-11-22T10:00:00Z", True),   # yanked
])


def lock_checks():
    expect_ok("valid lock returns the pinned version", outcome(lock.check_lock, LOCK), "11.49.1")
    expect_error("an unpinned spec is refused", outcome(lock.check_lock, LOCK.replace("cryptography==", "cryptography>=")),
                 "not an exact name==version pin")
    expect_error("a requirement without a hash is refused",
                 outcome(lock.check_lock, f"pymobiledevice3==1.0 --hash=sha256:{H1}\nsix==1.17.0\n"), "has no sha256 hash")
    expect_error("a malformed hash is refused", outcome(lock.check_lock, "pymobiledevice3==1.0 --hash=sha256:abc\n"),
                 "malformed hash")
    expect_error("an md5 hash is refused", outcome(lock.check_lock, f"pymobiledevice3==1.0 --hash=md5:{H1[:32]}\n"),
                 "malformed hash")
    expect_error("an index option is refused",
                 outcome(lock.check_lock, "--index-url https://evil.invalid/simple\n" + LOCK), "options are not allowed")
    expect_error("a URL requirement is refused",
                 outcome(lock.check_lock, f"pymobiledevice3 @ https://x.invalid/p.whl --hash=sha256:{H1}\n"),
                 "not an exact name==version pin")
    expect_error("a lock without pymobiledevice3 is refused",
                 outcome(lock.check_lock, f"six==1.17.0 --hash=sha256:{H1}\n"), "exactly once")
    expect_error("pymobiledevice3 under a marker is refused",
                 outcome(lock.check_lock, f"pymobiledevice3==1.0 ; sys_platform == 'darwin' --hash=sha256:{H1}\n"),
                 "exactly once")
    expect_error("a duplicate requirement is refused",
                 outcome(lock.check_lock, LOCK + f"cryptography==50.0.1 --hash=sha256:{H3}\n"), "listed twice")
    expect_ok("the same name under different markers is allowed",
              outcome(lock.check_lock, LOCK + f"pywin32==310 ; sys_platform == 'cygwin' --hash=sha256:{H4}\n"), "11.49.1")
    expect_error("an unknown marker variable is refused",
                 outcome(lock.check_lock, LOCK + f"x==1 ; platform_machine == 'arm64' --hash=sha256:{H4}\n"),
                 "unsupported marker term")
    expect_error("an empty lock is refused", outcome(lock.check_lock, "# nothing\n"), "no requirements")
    expect_error("a dangling continuation is refused", outcome(lock.check_lock, "pymobiledevice3==1.0 \\\n"),
                 "line continuation")
    expect_ok(".in pin is read", outcome(lock.pinned_version_from_in, "# c\npymobiledevice3==11.49.1\n"), "11.49.1")
    expect_error(".in range is refused", outcome(lock.pinned_version_from_in, "pymobiledevice3>=11.49.1\n"), "exactly")
    expect_error(".in with two lines is refused",
                 outcome(lock.pinned_version_from_in, "pymobiledevice3==1\nsix==1\n"), "exactly one requirement")


def marker_checks():
    env = lock.DARWIN_ENVIRONMENT
    cases = [
        ("sys_platform == 'darwin'", True),
        ("sys_platform == 'win32'", False),
        ("sys_platform != 'emscripten' and sys_platform != 'win32'", True),
        ("python_full_version < '3.14'", True),
        ("python_full_version >= '3.14'", False),
        ("python_version == '3.13'", True),
        ("sys_platform == 'win32' or platform_python_implementation != 'PyPy'", True),
        ("(sys_platform == 'win32' or sys_platform == 'linux') and python_version < '4'", False),
        ("sys_platform == 'win32' and python_version < '4' or os_name == 'posix'", True),
    ]
    for marker, value in cases:
        expect_ok(f"marker {marker!r} is {value}", outcome(lock.evaluate_marker, marker, env), value)
    expect_error("unbalanced marker is refused", outcome(lock.evaluate_marker, "(sys_platform == 'darwin'", env),
                 "marker")
    expect_error("ordering on a platform string is refused",
                 outcome(lock.evaluate_marker, "sys_platform < 'z'", env), "unsupported operator")


def wheel_checks():
    arm = "macosx_14_0_arm64"
    cases = [
        ("a-1-cp313-cp313-macosx_11_0_arm64.whl", True),
        ("a-1-cp313-cp313-macosx_10_13_universal2.whl", True),
        ("a-1-cp311-abi3-macosx_10_9_universal2.whl", True),
        ("a-1-py3-none-any.whl", True),
        ("a-1-py2.py3-none-any.whl", True),
        ("a-1-cp313-cp313-macosx_11_0_x86_64.whl", False),
        ("a-1-cp313-cp313-macosx_15_0_arm64.whl", False),
        ("a-1-cp312-cp312-macosx_11_0_arm64.whl", False),
        ("a-1-cp314-cp314-macosx_11_0_arm64.whl", False),
        ("a-1-cp313-cp313-manylinux_2_17_aarch64.whl", False),
        ("a-1.tar.gz", False),
    ]
    for name, value in cases:
        expect_ok(f"wheel {name} on arm64 is {value}", outcome(lock.wheel_supports, name, arm), value)
    expect_ok("universal2 wheel serves x86_64", outcome(lock.wheel_supports, cases[1][0], "macosx_14_0_x86_64"), True)
    expect_error("an unknown platform is refused", outcome(lock.wheel_supports, cases[0][0], "linux_x86_64"),
                 "unsupported platform")
    expect_ok("parse_python_version accepts 3.14", outcome(lock.parse_python_version, "3.14"), (3, 14))
    expect_error("parse_python_version refuses Python 2", outcome(lock.parse_python_version, "2.7"), "unsupported Python")
    expect_error("parse_python_version refuses patch version", outcome(lock.parse_python_version, "3.14.1"), "unsupported Python")
    expect_error("parse_python_version refuses leading zeros", outcome(lock.parse_python_version, "3.014"), "unsupported Python")
    expect_error("parse_python_version refuses non-ASCII digits", outcome(lock.parse_python_version, "3.١٤"), "unsupported Python")
    expect_error("parse_python_version refuses 3-digit minor", outcome(lock.parse_python_version, "3.100"), "unsupported Python")
    expect_ok("cp314 wheel serves Python 3.14 on arm64",
              outcome(lock.wheel_supports, "a-1-cp314-cp314-macosx_11_0_arm64.whl", arm, (3, 14)), True)
    expect_ok("cp313-only wheel does not serve Python 3.14",
              outcome(lock.wheel_supports, "a-1-cp313-cp313-macosx_11_0_arm64.whl", arm, (3, 14)), False)
    expect_ok("cp311-abi3 wheel serves Python 3.14",
              outcome(lock.wheel_supports, "a-1-cp311-abi3-macosx_10_9_universal2.whl", arm, (3, 14)), True)
    expect_ok("py3-none-any wheel serves Python 3.14",
              outcome(lock.wheel_supports, "a-1-py3-none-any.whl", arm, (3, 14)), True)


def pypi_checks():
    expect_ok("a correct lock verifies", verify())
    wrong = good_files()
    wrong[("cryptography", "50.0.2")] = [("cryptography-50.0.2-cp311-abi3-macosx_10_9_universal2.whl", "f" * 64, False)]
    expect_error("a hash PyPI does not publish fails", verify(files=wrong), "is not a file PyPI publishes")
    missing = good_files()
    del missing[("cryptography", "50.0.2")]
    expect_error("a version missing from PyPI fails", verify(files=missing), "does not exist on PyPI")
    yanked = good_files()
    yanked[("cryptography", "50.0.2")] = [("cryptography-50.0.2-cp311-abi3-macosx_10_9_universal2.whl", H3, True)]
    expect_error("a yanked version fails", verify(files=yanked), "is yanked")
    broken = good_files()
    broken[("cryptography", "50.0.2")] = OSError("connection reset")
    expect_error("a network error fails", verify(files=broken), "cannot fetch")
    server = good_files()
    server[("cryptography", "50.0.2")] = 503
    expect_error("an HTTP error fails", verify(files=server), "HTTP 503")
    sdist = good_files()
    sdist[("cryptography", "50.0.2")] = [("cryptography-50.0.2.tar.gz", H3, False)]
    expect_error("a source-only package fails", verify(files=sdist), "not allowed to build from source: cryptography")
    expect_ok("a named source allowance passes", verify(files=sdist, allowed={"cryptography"}))
    expect_error("an allowance that is no longer needed fails", verify(allowed={"cryptography"}), "no longer needed")
    intel = good_files()
    intel[("cryptography", "50.0.2")] = [("cryptography-50.0.2-cp311-abi3-macosx_11_0_x86_64.whl", H3, False)]
    expect_error("an Intel-only wheel does not serve arm64", verify(files=intel), "cryptography")
    expect_error("an unpinned lock fails before any fetch",
                 verify(text=LOCK.replace("cryptography==", "cryptography>=")), "not an exact")
    py314_lock = (
        LOCK
        + f"oldonly==1.0 ; python_full_version < '3.14' --hash=sha256:{H4}\n"
        + f"native==2.0 --hash=sha256:{H3}\n"
    )
    py314_files = good_files()
    py314_files[("oldonly", "1.0")] = [("oldonly-1.0.tar.gz", H4, False)]
    py314_files[("native", "2.0")] = [("native-2.0-cp314-cp314-macosx_11_0_arm64.whl", H3, False)]
    expect_ok("verify_pypi for 3.14 skips <3.14 markers and accepts cp314 wheels",
              outcome(lock.verify_pypi, py314_lock, ["macosx_14_0_arm64"], set(), pypi(py314_files), (3, 14)))
    py314_missing = dict(py314_files)
    py314_missing[("native", "2.0")] = [("native-2.0-cp313-cp313-macosx_11_0_arm64.whl", H3, False)]
    expect_error("verify_pypi for 3.14 rejects cp313-only native wheels",
                 outcome(lock.verify_pypi, py314_lock, ["macosx_14_0_arm64"], set(), pypi(py314_missing), (3, 14)),
                 "native")


def select_checks():
    expect_ok("newest release at least 7 days old is chosen", outcome(lock.select_version, NOW, RELEASES), "11.63.1")
    expect_error("a 3-day-old explicit version needs approval",
                 outcome(lock.select_version, NOW, RELEASES, version="11.64.0"), "needs emergency approval")
    expect_ok("an approved emergency version is accepted",
              outcome(lock.select_version, NOW, RELEASES, version="11.64.0", emergency_approved=True), "11.64.0")
    expect_error("a minimum age under 7 days needs approval",
                 outcome(lock.select_version, NOW, RELEASES, min_age_days=3), "needs the owner's emergency approval")
    expect_error("an explicit unknown version fails", outcome(lock.select_version, NOW, RELEASES, version="99.0"),
                 "does not exist")
    expect_error("an explicit yanked version fails", outcome(lock.select_version, NOW, RELEASES, version="11.63.5"),
                 "is yanked")
    young = releases_fixture([("1.0", "2026-11-29T10:00:00Z", False)])
    expect_error("no release old enough fails", outcome(lock.select_version, NOW, young), "at least 7 days old")
    edge = releases_fixture([("1.0", "2026-11-23T12:00:00Z", False), ("1.1", "2026-11-23T12:00:01Z", False)])
    expect_ok("exactly 7 days counts, one second less does not", outcome(lock.select_version, NOW, edge), "1.0")
    expect_ok("cutoff is now minus 7 days", outcome(lock.cutoff_timestamp, NOW), "2026-11-23T12:00:00Z")
    expect_error("a short cutoff needs approval", outcome(lock.cutoff_timestamp, NOW, 1), "emergency approval")


def probe_checks():
    full = sorted(lock.REQUIRED_CAPABILITIES)
    expect_ok("a full probe at the pinned version passes",
              outcome(lock.probe_check, json.dumps({"version": "11.49.1", "capabilities": full}), LOCK), "11.49.1")
    expect_error("a missing capability fails",
                 outcome(lock.probe_check, json.dumps({"version": "11.49.1", "capabilities": full[1:]}), LOCK),
                 "missing capabilities")
    expect_error("a different version fails",
                 outcome(lock.probe_check, json.dumps({"version": "11.63.1", "capabilities": full}), LOCK), "lock pins")
    expect_error("unreadable probe output fails", outcome(lock.probe_check, "Traceback", LOCK), "not JSON")


def cli_checks():
    def run(argv):
        out, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = lock.main(argv, fetch=RELEASES, now=NOW)
        except Exception as error:  # a crash is a failure, never an aborted run
            return None, f"CRASH {type(error).__name__}: {error}"
        return code, out.getvalue() + err.getvalue()
    code, text = run(["select"])
    report(code == 0 and text.strip() == "11.63.1", "CLI select prints the chosen version", repr((code, text)))
    code, text = run(["select", "--min-age-days", "1"])
    report(code == 1 and "emergency approval" in text, "CLI select refuses a short age", repr((code, text)))
    code, _ = run(["nonsense"])
    report(code == 2, "CLI usage error exits 2", repr(code))
    import tempfile
    with tempfile.TemporaryDirectory() as work:
        py314_cli_lock = LOCK + f"native314==2.0 --hash=sha256:{H3}\n"
        py314_cli_files = good_files()
        py314_cli_files[("native314", "2.0")] = [("native314-2.0-cp314-cp314-macosx_11_0_arm64.whl", H3, False)]
        lock_file = Path(work, "probe.lock")
        lock_file.write_text(py314_cli_lock, encoding="utf-8")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            default_code = lock.main(
                ["verify-pypi", str(lock_file), "--platform", "macosx_14_0_arm64"],
                fetch=pypi(py314_cli_files),
                now=NOW,
            )
        report(default_code == 1 and "native314" in err.getvalue(),
               "CLI verify-pypi rejects cp314-only wheel under default 3.13", repr((default_code, err.getvalue())))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            ok_code = lock.main(
                ["verify-pypi", str(lock_file), "--platform", "macosx_14_0_arm64", "--python-version", "3.14"],
                fetch=pypi(py314_cli_files),
                now=NOW,
            )
        report(ok_code == 0 and "verified" in out.getvalue(),
               "CLI verify-pypi --python-version 3.14 forwards target minor to wheel check", repr((ok_code, out.getvalue(), err.getvalue())))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            bad_code = lock.main(
                ["verify-pypi", str(lock_file), "--platform", "macosx_14_0_arm64", "--python-version", "3.014"],
                fetch=pypi(py314_cli_files),
                now=NOW,
            )
        report(bad_code == 1 and "unsupported Python" in err.getvalue(),
               "CLI verify-pypi refuses invalid --python-version", repr((bad_code, err.getvalue())))


def section(text, start, end=None):
    """The YAML steps from the one named `start` up to (not including) the one named `end`."""
    steps = re.split(r"(?m)^(?=\s+- name: )", text)
    names = [re.match(r"\s+- name: (.*)", s).group(1).strip() if re.match(r"\s+- name: ", s) else None for s in steps]
    if start not in names:
        return None
    return steps[names.index(start)], names


def run_step(step: str, archs: str, exists: bool):
    """Run a workflow step's script with fake `swift` and `lipo`; return its exit status."""
    import os
    import subprocess
    import tempfile
    match = re.search(r"(?m)^(\s+)run: \|\n((?:\1  .*\n|\s*\n)+)", step)
    if not match:
        return None
    indent = len(match.group(1)) + 2
    script = "\n".join(line[indent:] for line in match.group(2).splitlines())
    with tempfile.TemporaryDirectory() as work:
        bindir, out = Path(work, "bin"), Path(work, "out")
        bindir.mkdir()
        out.mkdir()
        if exists:
            Path(out, "PathChanger").write_text("binary")
        Path(bindir, "swift").write_text(f"#!/bin/sh\necho {out}\n")
        Path(bindir, "lipo").write_text('#!/bin/sh\n[ "$1" = "-archs" ] && [ -f "$2" ] || exit 1\necho "$FAKE_ARCHS"\n')
        for tool in ("swift", "lipo"):
            Path(bindir, tool).chmod(0o755)
        env = {"PATH": f"{bindir}:/usr/bin:/bin", "FAKE_ARCHS": archs, "HOME": work}
        result = subprocess.run(["/bin/bash", "-e", "-o", "pipefail", "-c", script], env=env,
                                capture_output=True, text=True, timeout=30, check=False)
        return result.returncode


BUMP_WORKFLOW = ROOT / ".github" / "workflows" / "pymobiledevice3-bump.yml"
FAKE_PYTHON = """#!/bin/sh
echo "$*" >> "$ARGS_LOG"
case "$2" in
  select) echo "${FAKE_VERSION:-11.63.1}" ;;
  cutoff) echo "2026-11-24T00:00:00Z" ;;
  check-lock) echo "11.49.1" ;;
esac
"""


def run_script(script: str, env: dict, fakes: dict):
    """Run a step script under bash -e with fake tools first on PATH; return (rc, recorded argv lines)."""
    import os
    import subprocess
    import tempfile
    with tempfile.TemporaryDirectory() as work:
        bindir = Path(work, "bin")
        bindir.mkdir()
        for name, body in fakes.items():
            Path(bindir, name).write_text(body)
            Path(bindir, name).chmod(0o755)
        args_log, output = Path(work, "args"), Path(work, "output")
        args_log.write_text("")
        full = {"PATH": f"{bindir}:/usr/bin:/bin", "HOME": work, "ARGS_LOG": str(args_log),
                "GITHUB_OUTPUT": str(output), **env}
        result = subprocess.run(["/bin/bash", "-e", "-o", "pipefail", "-c", script], env=full, cwd=work,
                                capture_output=True, text=True, timeout=30, check=False)
        recorded = args_log.read_text().splitlines()
        written = output.read_text() if output.exists() else ""
        return result.returncode, recorded, written


def step_script(text: str, name: str):
    """The `run: |` body of the named step, at any indentation."""
    match = re.search(r"(?ms)^(\s+)- name: " + re.escape(name) + r"\n(.*?)(?=^\1- name: |\Z)", text)
    if not match:
        return None
    body = re.search(r"(?m)^(\s+)run: \|\n((?:\1  .*\n|\s*\n)+)", match.group(2))
    if not body:
        return None
    indent = len(body.group(1)) + 2
    return "\n".join(line[indent:] for line in body.group(2).splitlines())


def run_blocks(text: str):
    return re.findall(r"(?m)^(\s+)run: \|\n((?:\1  .*\n|\s*\n)+)", text)


def bump_checks():
    """P1-2b: the weekly bump workflow stays off until the owner enables it, never merges,
    keeps the 7-day rule, and allows a younger version only with the owner's approval."""
    exists = BUMP_WORKFLOW.exists()
    report(exists, "the bump workflow is committed")
    text = BUMP_WORKFLOW.read_text(encoding="utf-8") if exists else ""
    found = re.search(r"(?ms)^on:\n(.*?)^permissions:", text)
    triggers = found.group(1) if found else ""
    report("  schedule:\n    - cron: " in triggers and "  workflow_dispatch:\n" in triggers,
           "bump runs weekly and on manual dispatch")
    report(not re.search(r"(?m)^  (push|pull_request|pull_request_target|workflow_run|release):", triggers),
           "bump has no other trigger")
    report(text.count("runs-on:") == 1 and
           "\n    if: vars.PYMOBILEDEVICE3_BUMP_ENABLED == 'true'\n    runs-on:" in text,
           "the only job is gated off until the owner sets PYMOBILEDEVICE3_BUMP_ENABLED")
    report(text.count("if:") == 1, "nothing else in the workflow carries a condition")
    report(bool(text) and all("${{" not in body for _, body in run_blocks(text)),
           "no expression is interpolated into a script (inputs reach scripts through env only)")
    forbidden = [word for word in ("gh pr merge", "--auto", "auto-merge", "automerge", "merge --", "git push origin main",
                                   "git push origin HEAD:main") if word in text]
    report(bool(text) and not forbidden, "bump never merges or enables auto-merge", str(forbidden))
    report("gh pr create" in text, "bump opens a pull request for review")
    report("permissions:\n  contents: write\n  pull-requests: write\n" in text and "write-all" not in text,
           "bump asks only for contents and pull-request write")
    uv_lock_path = ROOT / "scripts/requirements-uv.lock"
    uv_lock = uv_lock_path.read_text(encoding="utf-8") if uv_lock_path.exists() else ""
    uv_non_comment = "\n".join(line for line in uv_lock.splitlines() if not line.lstrip().startswith("#"))
    uv_lines = [line.split("#", 1)[0].strip() for line in re.sub(r"\\[ \t]*\n[ \t]*", " ", uv_non_comment).splitlines()]
    uv_entries = [line for line in uv_lines if line]
    uv_tokens = uv_entries[0].split() if len(uv_entries) == 1 else []
    uv_trailing = uv_tokens[1:]
    uv_hashes = [token.removeprefix("--hash=sha256:") for token in uv_trailing if token.startswith("--hash=sha256:")]
    text_active = re.sub(
        r"\\[ \t]*\n[ \t]*",
        " ",
        "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#")),
    )
    uv_install = next(
        (line for line in text_active.splitlines() if "pip install" in line and "-r scripts/requirements-uv.lock" in line),
        "",
    )
    report(len(uv_entries) == 1 and uv_tokens[0] == "uv==0.13.10" and bool(uv_hashes) and
           all(token.startswith("--hash=sha256:") for token in uv_trailing) and
           all(re.fullmatch(r"[0-9a-f]{64}", digest) for digest in uv_hashes) and
           all(flag in uv_install for flag in ("--isolated", "--require-hashes", "--only-binary :all:")),
           "bump uses the same uv as the committed lock, hash-checked, wheels only", uv_install.strip())
    compile_line = next((l for l in text.splitlines() if "uv pip compile" in l), "")
    report(all(flag in compile_line for flag in ("--universal", "--generate-hashes", "--python-version 3.13",
                                                   '--exclude-newer "$cutoff"')),
           "bump compiles a universal hashed 3.13 lock behind the age cutoff", compile_line.strip())
    install = next((l for l in text.splitlines() if "pip install" in l and "-r scripts/requirements-location.lock" in l), "")
    report(all(flag in install for flag in ("--isolated", "--require-hashes", "--only-binary :all:")),
           "bump installs the new lock hash-checked, wheels only", install.strip())
    compile_step = step_script(text, "Compile, Verify and Probe the New Lock") or ""
    compile_active = "\n".join(line for line in compile_step.splitlines() if not line.lstrip().startswith("#"))
    report('PY="$(brew --prefix python@3.13)/bin/python3.13"' in compile_active
           and '"$PY" -m venv "$RUNNER_TEMP/tools"' in compile_active
           and '"$PY" -m venv "$RUNNER_TEMP/runtime"' in compile_active,
           "bump derives PY from brew --prefix python@3.13 and uses it to create both venvs")
    for needle, name in [
        ("pymobiledevice3_lock.py check-lock scripts/requirements-location.lock --in scripts/requirements-location.in",
         "bump checks the new lock against its input"),
        ("pymobiledevice3_lock.py verify-pypi scripts/requirements-location.lock --platform macosx_14_0_arm64",
         "bump verifies the new lock against PyPI"),
        ("pymobiledevice3_lock.py probe-check", "bump runs the capability probe against the new lock"),
        ("scripts/run-python-tests.sh", "bump runs the Python tests"),
    ]:
        report(needle in text, name)

    select = step_script(text, "Select Version") if text else None
    report(select is not None, "bump has a Select Version step")
    if select is None:
        return
    fakes = {"python3": FAKE_PYTHON}
    rc, calls, written = run_script(select, {"GITHUB_EVENT_NAME": "schedule"}, fakes)
    picks = [c for c in calls if c.split()[1:2] == ["select"]]
    report(rc == 0 and picks and "--min-age-days 7" in picks[0] and "--emergency-approved" not in " ".join(calls),
           "a scheduled bump keeps the 7-day minimum age", f"rc={rc} {calls}")
    report("version=11.63.1" in written, "the selected version is a step output", written)
    rc, calls, _ = run_script(select, {"GITHUB_EVENT_NAME": "workflow_dispatch", "INPUT_VERSION": "11.63.1",
                                       "INPUT_EMERGENCY": "yes"}, fakes)
    report(rc == 0 and "--emergency-approved" not in " ".join(calls) and
           any("--min-age-days 7" in c and "--version 11.63.1" in c for c in calls),
           "only the exact word APPROVED lifts the age rule", f"rc={rc} {calls}")
    rc, calls, _ = run_script(select, {"GITHUB_EVENT_NAME": "workflow_dispatch", "INPUT_VERSION": "11.63.1",
                                       "INPUT_EMERGENCY": "APPROVED"}, fakes)
    report(rc == 0 and any("--min-age-days 0 --emergency-approved --version 11.63.1" in c for c in calls),
           "an owner-approved emergency bump selects the exact version", f"rc={rc} {calls}")
    rc, calls, _ = run_script(select, {"GITHUB_EVENT_NAME": "workflow_dispatch", "INPUT_EMERGENCY": "APPROVED"}, fakes)
    report(rc != 0 and not calls, "an emergency bump without an exact version is refused", f"rc={rc} {calls}")
    rc, calls, _ = run_script(select, {"GITHUB_EVENT_NAME": "schedule", "INPUT_VERSION": "11.63.1",
                                       "INPUT_EMERGENCY": "APPROVED"}, fakes)
    report(rc != 0 and not calls, "an emergency bump outside a manual run is refused", f"rc={rc} {calls}")


def probe_script_checks():
    """P1-2b: the bump workflow runs the app's own capability probe, extracted from Swift."""
    swift = (ROOT / "PathChanger" / "Core" / "PythonPathResolver.swift").read_text(encoding="utf-8")
    ok, script = outcome(lock.extract_probe_script, swift)
    report(ok and "import json" in script and "pymobiledevice3" in script and '"""#' not in script,
           "the probe script is extracted from PythonPathResolver.swift", str(script)[:80])
    report(ok and not script.startswith(" "), "the extracted probe is dedented like Swift does")
    fixture = 'x\n    static let pymobiledevice3CapabilityProbeScript = #"""\n    import json\n      print(1)\n    """#\n'
    expect_ok("a fixture probe is dedented to its closing delimiter", outcome(lock.extract_probe_script, fixture),
              "import json\n  print(1)")
    expect_error("a Swift file without the probe is refused", outcome(lock.extract_probe_script, "let x = 1\n"),
                 "probe")


def static_checks():
    scripts = ROOT / "scripts"
    lock_path, in_path = scripts / "requirements-location.lock", scripts / "requirements-location.in"
    report(lock_path.exists() and in_path.exists(), "the lock and its input are committed")
    if lock_path.exists() and in_path.exists():
        ok, pinned = outcome(lock.check_lock, lock_path.read_text(encoding="utf-8"))
        declared = outcome(lock.pinned_version_from_in, in_path.read_text(encoding="utf-8"))
        report(ok is True and declared == (True, pinned), "committed lock is valid and matches its input",
               repr((pinned, declared)))
    report(not (scripts / "requirements-location.source-allowed").exists(),
           "no source-build allowances exist (all packages ship arm64 wheels)")

    swift = (ROOT / "PathChanger" / "Core" / "PythonPathResolver.swift").read_text(encoding="utf-8")
    block = re.search(r"requiredPymobiledevice3Capabilities[^=]*=\s*\[(.*?)\]", swift, re.S)
    names = set(re.findall(r'"([a-z_]+)"', block.group(1))) if block else set()
    report(names == set(lock.REQUIRED_CAPABILITIES), "capability list matches the Swift contract", repr(names))
    python = re.search(r"requiredPythonVersion\s*=\s*\(major:\s*(\d+),\s*minor:\s*(\d+)\)", swift)
    report(bool(python) and (int(python.group(1)), int(python.group(2))) == lock.PYTHON_VERSION,
           "Python minor version matches the Swift contract")

    ci = (ROOT / ".circleci" / "config.yml").read_text(encoding="utf-8")
    found = re.search(r"(?m)^(\s+)name: Verify Location Lock Against PyPI\n\1command: \|\n((?:\1  .*\n)+)", ci)
    report(found is not None, "CI verifies the committed lock against PyPI")
    if found:
        step = found.group(2)
        report("pymobiledevice3_lock.py check-lock scripts/requirements-location.lock --in scripts/requirements-location.in" in step
               and "pymobiledevice3_lock.py verify-pypi scripts/requirements-location.lock --platform macosx_14_0_arm64" in step
               and "${{" not in step, "CI lock step checks the pin, the input and every hash for arm64")

    release = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
    found = section(release, "Verify Release Architecture")
    report(found is not None, "release verifies the built architecture")
    if found:
        step, order = found
        report(order.index("Build Release") < order.index("Verify Release Architecture") < order.index("Create Signed App Bundle"),
               "architecture is checked after the build and before signing")
        report("lipo -archs" in step and "${{" not in step, "architecture step reads the executable with lipo")
        for archs, exists, passes in [("arm64", True, True), ("x86_64 arm64", True, False), ("arm64 x86_64", True, False),
                                      ("x86_64", True, False), ("", True, False), ("arm64", False, False)]:
            code = run_step(step, archs, exists)
            report((code == 0) == passes and code is not None,
                   f"architecture step {'passes' if passes else 'fails'} for {archs or 'no'} archs"
                   f"{'' if exists else ' (no executable)'}", repr(code))


PYTHON_PROBE_WORKFLOW = ROOT / ".github" / "workflows" / "python-compatibility-probe.yml"


def python_probe_workflow_checks():
    """Monthly non-blocking Python-next compatibility probe: read-only, never mutates repo,
    never auto-merges, and exercises the real hashed-lock + PyPI arm64 + 6-capability probe."""
    exists = PYTHON_PROBE_WORKFLOW.exists()
    report(exists, "the Python compatibility probe workflow is committed")
    text = PYTHON_PROBE_WORKFLOW.read_text(encoding="utf-8") if exists else ""
    found = re.search(r"(?ms)^on:\n(.*?)^permissions:", text)
    triggers = found.group(1) if found else ""
    report("  schedule:\n    - cron: " in triggers and "  workflow_dispatch:\n" in triggers,
           "python probe runs on schedule and manual dispatch")
    report(not re.search(r"(?m)^  (push|pull_request|pull_request_target|workflow_run|release):", triggers),
           "python probe has no PR/push/release trigger so it never blocks merges")
    report("permissions:\n  contents: read\n" in text
           and not re.search(r"(?m)^[ \t]+permissions:", text)
           and "write" not in text.split("permissions:", 1)[-1].split("jobs:", 1)[0],
           "python probe holds strictly read-only contents permission with no job-level overrides")
    report(bool(text) and all("${{" not in body for _, body in run_blocks(text)),
           "python probe interpolates no expression into run blocks")
    forbidden = [word for word in ("git push", "git commit", "gh pr ", "auto-merge", "write-all") if word in text]
    report(bool(text) and not forbidden, "python probe never pushes, commits, or opens/merges PRs", str(forbidden))
    text_active = re.sub(
        r"\\[ \t]*\n[ \t]*",
        " ",
        "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#")),
    )
    uv_install = next(
        (line for line in text_active.splitlines() if "pip install" in line and "-r scripts/requirements-uv.lock" in line),
        "",
    )
    report(all(flag in uv_install for flag in ("--isolated", "--require-hashes", "--only-binary :all:")),
           "python probe installs pinned uv hash-checked and wheels-only", uv_install.strip())
    for needle, name in [
        ("pymobiledevice3_lock.py cutoff --min-age-days 7",
         "python probe computes the 7-day cutoff"),
        ('pip compile scripts/requirements-location.in --universal --generate-hashes --python-version "$TARGET_PYTHON" --exclude-newer "$cutoff"',
         "python probe compiles a temporary hashed lock for TARGET_PYTHON behind the 7-day cutoff"),
        ('pymobiledevice3_lock.py check-lock "$RUNNER_TEMP/probe-requirements.lock" --in scripts/requirements-location.in',
         "python probe checks the temporary lock against requirements-location.in"),
        ('pymobiledevice3_lock.py verify-pypi "$RUNNER_TEMP/probe-requirements.lock" --platform macosx_14_0_arm64 --python-version "$TARGET_PYTHON"',
         "python probe verifies arm64 wheels for TARGET_PYTHON against PyPI"),
        ('--isolated --disable-pip-version-check --no-input --require-hashes --only-binary :all: -r "$RUNNER_TEMP/probe-requirements.lock"',
         "python probe installs the temporary lock hash-checked and wheels-only"),
        ("pymobiledevice3_lock.py probe-check", "python probe validates all six capabilities"),
        ("unittest discover -s Tests/python", "python probe runs the location helper unit tests under TARGET_PYTHON"),
        ('brew --prefix "python@${TARGET_PYTHON}"', "python probe resolves Homebrew python via brew --prefix"),
        ('"$unit_last" != "OK"', "python probe rejects skipped or zero unittest results"),
    ]:
        report(needle in text, name)
    validate = step_script(text, "Validate Target Python Version") if text else None
    report(validate is not None, "python probe has a Validate Target Python Version step")
    if validate is not None:
        rc, _, written = run_script(validate, {"INPUT_PYTHON_VERSION": "3.14"}, {})
        report(rc == 0 and written == "python_version=3.14\n", "valid 3.14 target is accepted", repr((rc, written)))
        rc, _, written = run_script(validate, {"INPUT_PYTHON_VERSION": ""}, {})
        report(rc == 0 and written == "python_version=3.14\n", "empty target defaults to 3.14", repr((rc, written)))
        rc, _, written = run_script(validate, {"INPUT_PYTHON_VERSION": "3.13"}, {})
        report(rc == 0 and written == "python_version=3.13\n", "3.13 boundary target is accepted", repr((rc, written)))
        for bad in ("2.7", "3.12", "3.14; rm -rf /", "3.14.1", "../3.14", "abc",
                    "3.14\npython_version=evil", "evil\n3.14", "3.14\n"):
            rc, _, _ = run_script(validate, {"INPUT_PYTHON_VERSION": bad}, {})
            report(rc != 0, f"invalid target {bad!r} is rejected", repr(rc))


def main() -> int:
    for checks in (lock_checks, marker_checks, wheel_checks, pypi_checks,
                   select_checks, probe_checks, cli_checks, static_checks, bump_checks,
                   probe_script_checks, python_probe_workflow_checks):
        try:
            checks()
        except Exception as error:  # a crashed section counts as one failure
            report(False, f"{checks.__name__} completed", f"CRASH {type(error).__name__}: {error}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
