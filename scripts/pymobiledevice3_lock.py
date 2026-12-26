#!/usr/bin/env python3
"""Check and update PathChanger's hashed pymobiledevice3 lock (owner decision P1-2, 2026-11-30).

The managed location runtime installs exactly the versions in
scripts/requirements-location.lock with `pip install --require-hashes
--only-binary :all:`. This tool is the gate around that file:

  check-lock LOCK            every requirement is name==version with sha256 hashes
  verify-pypi LOCK           every pinned version exists on PyPI, is not yanked,
                             every hash is a published file digest, and every
                             requirement that applies on macOS has a wheel for
                             each --platform
  select                     newest pymobiledevice3 release at least --min-age-days
                             old (never fewer than 7 without --emergency-approved)
  cutoff                     the --exclude-newer timestamp for the same age rule
  probe-check REPORT LOCK    a capability probe report has all six capabilities
                             and the version the lock pins

Exit status: 0 ok, 1 check failed, 2 usage error.
"""

import argparse
import datetime as dt
import json
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

PYPI = "https://pypi.org/pypi"
PACKAGE = "pymobiledevice3"
MIN_AGE_DAYS = 7
PYTHON_VERSION = (3, 13)
MAX_BODY_BYTES = 20 * 1024 * 1024
# The six capabilities PathChanger uses (PythonPathResolver.pymobiledevice3CapabilityProbeScript).
REQUIRED_CAPABILITIES = frozenset({
    "create_using_tcp",
    "create_using_usbmux",
    "dvt_provider",
    "location_simulation",
    "preferred_rsd_tunnel",
    "remote_service_discovery",
})
# Target environment builder for CPython 3.x on macOS (default: shipped Python 3.13).
def parse_python_version(value: str) -> Tuple[int, int]:
    match = re.fullmatch(r"3\.(1[1-9]|[2-9][0-9])", value.strip(), re.ASCII)
    if not match or int(match.group(1)) < 11:
        raise CheckError(f"unsupported Python version {value!r} (expected 3.11-3.99 minor such as 3.13 or 3.14)")
    return (3, int(match.group(1)))


def darwin_environment(python_version: Tuple[int, int] = PYTHON_VERSION) -> Dict[str, str]:
    version_text = f"{python_version[0]}.{python_version[1]}"
    return {
        "sys_platform": "darwin",
        "platform_system": "Darwin",
        "os_name": "posix",
        "implementation_name": "cpython",
        "platform_python_implementation": "CPython",
        "python_version": version_text,
        "python_full_version": f"{version_text}.99",
    }


DARWIN_ENVIRONMENT = darwin_environment(PYTHON_VERSION)
VERSION_MARKERS = {"python_version", "python_full_version"}

Fetch = Callable[[str], Tuple[int, bytes]]


class CheckError(Exception):
    pass


def normalize(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


# ---------------------------------------------------------------- lock parsing

REQUIREMENT = re.compile(
    r"^(?P<name>[A-Za-z0-9][A-Za-z0-9._-]*)==(?P<version>[A-Za-z0-9.+!_-]+)"
    r"(?:\s*;\s*(?P<marker>.+?))?\s*$"
)
HASH = re.compile(r"^--hash=sha256:(?P<digest>[0-9a-f]{64})$")


class Requirement:
    def __init__(self, name: str, version: str, marker: Optional[str], hashes: List[str], line: int):
        self.name = normalize(name)
        self.version = version
        self.marker = marker
        self.hashes = hashes
        self.line = line


def logical_lines(text: str) -> Iterable[Tuple[int, str]]:
    current: List[str] = []
    start = 0
    for number, raw in enumerate(text.splitlines(), 1):
        line = "" if raw.lstrip().startswith("#") else raw.rstrip()
        if not current:
            start = number
        if line.endswith("\\"):
            current.append(line[:-1].strip())
            continue
        current.append(line.strip())
        joined = " ".join(part for part in current if part)
        current = []
        if joined:
            yield start, joined
    if current:
        raise CheckError("lock ends with a line continuation")


def parse_lock(text: str) -> List[Requirement]:
    requirements: List[Requirement] = []
    for number, line in logical_lines(text):
        tokens = line.split(" --hash=")
        head = tokens[0].strip()
        if head.startswith("-"):
            raise CheckError(f"line {number}: options are not allowed in the lock: {head!r}")
        match = REQUIREMENT.match(head)
        if not match:
            raise CheckError(f"line {number}: not an exact name==version pin: {head!r}")
        hashes = []
        for token in tokens[1:]:
            hashed = HASH.match("--hash=" + token.strip())
            if not hashed:
                raise CheckError(f"line {number}: malformed hash {token.strip()!r}")
            hashes.append(hashed.group("digest"))
        if not hashes:
            raise CheckError(f"line {number}: {match.group('name')} has no sha256 hash")
        marker = match.group("marker")
        requirements.append(Requirement(
            match.group("name"), match.group("version"),
            marker.strip() if marker else None, hashes, number,
        ))
    return requirements


def check_lock(text: str) -> str:
    """Validate the lock statically and return the pinned pymobiledevice3 version."""
    requirements = parse_lock(text)
    if not requirements:
        raise CheckError("lock has no requirements")
    seen: Dict[Tuple[str, Optional[str]], int] = {}
    for requirement in requirements:
        key = (requirement.name, requirement.marker)
        if key in seen:
            raise CheckError(f"line {requirement.line}: {requirement.name} is listed twice (line {seen[key]})")
        seen[key] = requirement.line
        if requirement.marker is not None:
            evaluate_marker(requirement.marker, DARWIN_ENVIRONMENT)  # rejects unknown markers
    pins = [r for r in requirements if r.name == PACKAGE]
    if len(pins) != 1 or pins[0].marker is not None:
        raise CheckError(f"lock must pin {PACKAGE} exactly once, unconditionally")
    return pins[0].version


def pinned_version_from_in(text: str) -> str:
    lines = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]
    if len(lines) != 1:
        raise CheckError("requirements-location.in must contain exactly one requirement")
    match = re.fullmatch(rf"{PACKAGE}==([0-9][0-9.]*)", lines[0])
    if not match:
        raise CheckError(f"requirements-location.in must pin {PACKAGE} exactly, got {lines[0]!r}")
    return match.group(1)


# ------------------------------------------------------------------ markers

MARKER_TOKEN = re.compile(r"\s*(\(|\)|and\b|or\b|[A-Za-z_]+|'[^']*'|\"[^\"]*\"|==|!=|<=|>=|<|>)")


def version_tuple(value: str) -> Tuple[int, ...]:
    parts = value.split(".")
    if not all(part.isdigit() for part in parts):
        raise CheckError(f"unsupported version {value!r}")
    return tuple(int(part) for part in parts)


def evaluate_marker(marker: str, environment: Dict[str, str]) -> bool:
    tokens: List[str] = []
    position = 0
    while position < len(marker):
        if marker[position].isspace():
            position += 1
            continue
        match = MARKER_TOKEN.match(marker, position)
        if not match:
            raise CheckError(f"cannot parse marker {marker!r}")
        tokens.append(match.group(1))
        position = match.end()

    index = 0

    def peek() -> Optional[str]:
        return tokens[index] if index < len(tokens) else None

    def take() -> str:
        nonlocal index
        if index >= len(tokens):
            raise CheckError(f"truncated marker {marker!r}")
        index += 1
        return tokens[index - 1]

    def comparison() -> bool:
        if peek() == "(":
            take()
            value = disjunction()
            if take() != ")":
                raise CheckError(f"unbalanced marker {marker!r}")
            return value
        variable, operator, literal = take(), take(), take()
        if variable not in environment or literal[:1] not in ("'", '"'):
            raise CheckError(f"unsupported marker term {variable} {operator} {literal}")
        left, right = environment[variable], literal[1:-1]
        if variable in VERSION_MARKERS:
            left_v, right_v = version_tuple(left), version_tuple(right)
            width = max(len(left_v), len(right_v))
            left_v += (0,) * (width - len(left_v))
            right_v += (0,) * (width - len(right_v))
            results = {
                "==": left_v == right_v, "!=": left_v != right_v, "<": left_v < right_v,
                "<=": left_v <= right_v, ">": left_v > right_v, ">=": left_v >= right_v,
            }
            if operator not in results:
                raise CheckError(f"unsupported operator {operator}")
            return results[operator]
        if operator not in ("==", "!="):
            raise CheckError(f"unsupported operator {operator} for {variable}")
        return (left == right) == (operator == "==")

    def conjunction() -> bool:
        value = comparison()
        while peek() == "and":
            take()
            other = comparison()
            value = value and other
        return value

    def disjunction() -> bool:
        value = conjunction()
        while peek() == "or":
            take()
            other = conjunction()
            value = value or other
        return value

    result = disjunction()
    if index != len(tokens):
        raise CheckError(f"trailing tokens in marker {marker!r}")
    return result


# ------------------------------------------------------------------- wheels

def wheel_supports(filename: str, platform: str, python_version: Tuple[int, int] = PYTHON_VERSION) -> bool:
    """True when a wheel installs on CPython `python_version` for `platform` (macosx_<major>_<minor>_<arch>)."""
    match = re.fullmatch(r"macosx_(\d+)_(\d+)_(arm64|x86_64)", platform)
    if not match:
        raise CheckError(f"unsupported platform {platform!r}")
    target = (int(match.group(1)), int(match.group(2)))
    arch = match.group(3)
    if not filename.endswith(".whl"):
        return False
    parts = filename[:-4].split("-")
    if len(parts) not in (5, 6):
        return False
    python_tags, abi_tags, platform_tags = parts[-3].split("."), parts[-2].split("."), parts[-1].split(".")
    minor = python_version[1]

    def interpreter_ok(python_tag: str, abi_tag: str) -> bool:
        if python_tag == f"cp3{minor}":
            return abi_tag in (f"cp3{minor}", "abi3", "none")
        cp = re.fullmatch(r"cp3(\d+)", python_tag)
        if cp and abi_tag == "abi3":
            return int(cp.group(1)) <= minor
        py = re.fullmatch(r"py3(\d*)", python_tag)
        if py and abi_tag == "none":
            return py.group(1) == "" or int(py.group(1)) <= minor
        return False

    def platform_ok(tag: str) -> bool:
        if tag == "any":
            return True
        mac = re.fullmatch(r"macosx_(\d+)_(\d+)_(\w+)", tag)
        if not mac or (int(mac.group(1)), int(mac.group(2))) > target:
            return False
        accepted = {"arm64": {"arm64", "universal2"}, "x86_64": {"x86_64", "universal2", "intel", "universal"}}
        return mac.group(3) in accepted[arch]

    return any(
        interpreter_ok(p, a) and platform_ok(t)
        for p in python_tags for a in abi_tags for t in platform_tags
    )


# --------------------------------------------------------------------- PyPI

def http_fetch(url: str) -> Tuple[int, bytes]:
    request = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "pathchanger-lock-check"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.status, response.read(MAX_BODY_BYTES + 1)
    except urllib.error.HTTPError as error:
        return error.code, b""


def fetch_json(fetch: Fetch, url: str, what: str) -> dict:
    try:
        status, body = fetch(url)
    except (OSError, urllib.error.URLError) as error:
        raise CheckError(f"{what}: cannot fetch {url}: {error}") from error
    if status == 404:
        raise CheckError(f"{what} does not exist on PyPI ({url})")
    if status != 200:
        raise CheckError(f"{what}: HTTP {status} from {url}")
    if len(body) > MAX_BODY_BYTES:
        raise CheckError(f"{what}: response larger than {MAX_BODY_BYTES} bytes")
    try:
        data = json.loads(body)
    except ValueError as error:
        raise CheckError(f"{what}: response is not JSON: {error}") from error
    if not isinstance(data, dict):
        raise CheckError(f"{what}: response is not a JSON object")
    return data


def verify_pypi(
    text: str,
    platforms: Sequence[str],
    source_allowed: Set[str],
    fetch: Fetch = http_fetch,
    python_version: Tuple[int, int] = PYTHON_VERSION,
) -> List[str]:
    """Verify the lock against PyPI; return report lines. Raises CheckError on any failure."""
    check_lock(text)
    requirements = parse_lock(text)
    environment = darwin_environment(python_version)
    report: List[str] = []
    needs_source: Set[str] = set()
    for requirement in requirements:
        what = f"{requirement.name}=={requirement.version}"
        data = fetch_json(fetch, f"{PYPI}/{requirement.name}/{requirement.version}/json", what)
        files = data.get("urls")
        if not isinstance(files, list) or not files:
            raise CheckError(f"{what} has no files on PyPI")
        published: Dict[str, dict] = {}
        for entry in files:
            if not isinstance(entry, dict) or not isinstance(entry.get("digests"), dict):
                raise CheckError(f"{what}: malformed file entry")
            digest = entry["digests"].get("sha256")
            if not isinstance(digest, str) or not isinstance(entry.get("filename"), str):
                raise CheckError(f"{what}: malformed file entry")
            if entry.get("yanked"):
                raise CheckError(f"{what} is yanked on PyPI")
            published[digest] = entry
        for digest in requirement.hashes:
            if digest not in published:
                raise CheckError(f"{what}: hash {digest} is not a file PyPI publishes for this version")
        if requirement.marker is not None and not evaluate_marker(requirement.marker, environment):
            continue
        locked_files = [published[d]["filename"] for d in requirement.hashes]
        for platform in platforms:
            if not any(wheel_supports(name, platform, python_version) for name in locked_files):
                needs_source.add(requirement.name)
                report.append(f"no {platform} wheel: {what}")
    unexpected = sorted(needs_source - source_allowed)
    if unexpected:
        raise CheckError("no wheel for a shipped platform and not allowed to build from source: " + ", ".join(unexpected))
    stale = sorted(source_allowed - needs_source)
    if stale:
        raise CheckError("source-build allowance no longer needed (remove it): " + ", ".join(stale))
    report.append(f"verified {len(requirements)} requirements against PyPI")
    return report


def release_times(fetch: Fetch) -> Dict[str, Tuple[dt.datetime, bool]]:
    data = fetch_json(fetch, f"{PYPI}/{PACKAGE}/json", PACKAGE)
    releases = data.get("releases")
    if not isinstance(releases, dict):
        raise CheckError(f"{PACKAGE}: release list missing")
    result: Dict[str, Tuple[dt.datetime, bool]] = {}
    for version, files in releases.items():
        if not isinstance(files, list) or not files:
            continue
        try:
            first = min(
                dt.datetime.fromisoformat(f["upload_time_iso_8601"].replace("Z", "+00:00")) for f in files
            )
        except (KeyError, TypeError, ValueError) as error:
            raise CheckError(f"{PACKAGE} {version}: malformed upload time") from error
        result[version] = (first, any(f.get("yanked") for f in files))
    return result


def is_final_release(version: str) -> bool:
    return re.fullmatch(r"\d+(\.\d+)*", version) is not None


def select_version(
    now: dt.datetime,
    fetch: Fetch = http_fetch,
    min_age_days: int = MIN_AGE_DAYS,
    version: Optional[str] = None,
    emergency_approved: bool = False,
) -> str:
    if min_age_days < MIN_AGE_DAYS and not emergency_approved:
        raise CheckError(f"minimum age below {MIN_AGE_DAYS} days needs the owner's emergency approval")
    releases = release_times(fetch)
    cutoff = now - dt.timedelta(days=min_age_days)
    if version is not None:
        if version not in releases:
            raise CheckError(f"{PACKAGE} {version} does not exist on PyPI")
        uploaded, yanked = releases[version]
        if yanked:
            raise CheckError(f"{PACKAGE} {version} is yanked")
        if uploaded > cutoff and not emergency_approved:
            raise CheckError(f"{PACKAGE} {version} is younger than {min_age_days} days; needs emergency approval")
        return version
    candidates = [
        (version_tuple(v), v) for v, (uploaded, yanked) in releases.items()
        if is_final_release(v) and not yanked and uploaded <= cutoff
    ]
    if not candidates:
        raise CheckError(f"no {PACKAGE} release is at least {min_age_days} days old")
    return max(candidates)[1]


def cutoff_timestamp(now: dt.datetime, min_age_days: int = MIN_AGE_DAYS, emergency_approved: bool = False) -> str:
    if min_age_days < MIN_AGE_DAYS and not emergency_approved:
        raise CheckError(f"minimum age below {MIN_AGE_DAYS} days needs the owner's emergency approval")
    return (now - dt.timedelta(days=min_age_days)).astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def probe_check(report_text: str, lock_text: str) -> str:
    pinned = check_lock(lock_text)
    try:
        report = json.loads(report_text)
    except ValueError as error:
        raise CheckError(f"probe report is not JSON: {error}") from error
    if not isinstance(report, dict) or not isinstance(report.get("capabilities"), list):
        raise CheckError("probe report has no capability list")
    missing = sorted(REQUIRED_CAPABILITIES - set(report["capabilities"]))
    if missing:
        raise CheckError("probe is missing capabilities: " + ", ".join(missing))
    if report.get("version") != pinned:
        raise CheckError(f"probe reports {PACKAGE} {report.get('version')!r}, lock pins {pinned}")
    return pinned


PROBE_LITERAL = re.compile(
    r'static let pymobiledevice3CapabilityProbeScript = #"""\n(.*?)\n([ \t]*)"""#', re.DOTALL
)


def extract_probe_script(swift_text: str) -> str:
    """The app's capability probe, from its Swift raw multi-line literal, dedented to the
    closing delimiter exactly as Swift does (one source for the app and the bump workflow)."""
    match = PROBE_LITERAL.search(swift_text)
    if not match:
        raise CheckError("no pymobiledevice3CapabilityProbeScript probe literal in the Swift source")
    indent = match.group(2)
    lines = []
    for line in match.group(1).split("\n"):
        if line.startswith(indent):
            lines.append(line[len(indent):])
        elif not line.strip():
            lines.append("")
        else:
            raise CheckError("probe literal line is indented less than its closing delimiter")
    return "\n".join(lines)  # Swift drops the line break before the closing delimiter


# --------------------------------------------------------------------- main

def read_allowed(path: Optional[Path]) -> Set[str]:
    if path is None or not path.exists():
        return set()
    names = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        entry = line.split("#", 1)[0].strip()
        if entry:
            names.add(normalize(entry))
    return names


def main(argv: Optional[List[str]] = None, fetch: Fetch = http_fetch, now: Optional[dt.datetime] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("check-lock")
    p.add_argument("lock", type=Path)
    p.add_argument("--in", dest="infile", type=Path)
    p = sub.add_parser("verify-pypi")
    p.add_argument("lock", type=Path)
    p.add_argument("--platform", action="append", required=True)
    p.add_argument("--source-allowed", type=Path)
    p.add_argument("--python-version", default=f"{PYTHON_VERSION[0]}.{PYTHON_VERSION[1]}")
    for name in ("select", "cutoff"):
        p = sub.add_parser(name)
        p.add_argument("--min-age-days", type=int, default=MIN_AGE_DAYS)
        p.add_argument("--emergency-approved", action="store_true")
        if name == "select":
            p.add_argument("--version")
    p = sub.add_parser("probe-script")
    p.add_argument("swift", type=Path)
    p = sub.add_parser("probe-check")
    p.add_argument("report", type=Path)
    p.add_argument("lock", type=Path)
    try:
        args = parser.parse_args(argv)
    except SystemExit as error:
        return 2 if error.code else 0
    now = now or dt.datetime.now(dt.timezone.utc)
    try:
        if args.command == "check-lock":
            pinned = check_lock(args.lock.read_text(encoding="utf-8"))
            if args.infile is not None:
                declared = pinned_version_from_in(args.infile.read_text(encoding="utf-8"))
                if declared != pinned:
                    raise CheckError(f"{args.infile} pins {declared}, lock pins {pinned}")
            print(pinned)
        elif args.command == "verify-pypi":
            target_python = parse_python_version(args.python_version)
            for line in verify_pypi(
                args.lock.read_text(encoding="utf-8"),
                args.platform,
                read_allowed(args.source_allowed),
                fetch,
                target_python,
            ):
                print(line)
        elif args.command == "select":
            print(select_version(now, fetch, args.min_age_days, args.version, args.emergency_approved))
        elif args.command == "cutoff":
            print(cutoff_timestamp(now, args.min_age_days, args.emergency_approved))
        elif args.command == "probe-script":
            print(extract_probe_script(args.swift.read_text(encoding="utf-8")), end="")
        else:
            print(probe_check(args.report.read_text(encoding="utf-8"), args.lock.read_text(encoding="utf-8")))
    except (CheckError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
