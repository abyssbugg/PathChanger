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

    ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    found = section(ci, "Verify Location Lock Against PyPI")
    report(found is not None, "CI verifies the committed lock against PyPI")
    if found:
        step, _ = found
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


def main() -> int:
    for checks in (lock_checks, marker_checks, wheel_checks, pypi_checks,
                   select_checks, probe_checks, cli_checks, static_checks):
        try:
            checks()
        except Exception as error:  # a crashed section counts as one failure
            report(False, f"{checks.__name__} completed", f"CRASH {type(error).__name__}: {error}")
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
