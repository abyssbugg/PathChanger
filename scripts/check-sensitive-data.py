#!/usr/bin/env python3
"""Sensitive-data gate for git-tracked files — production remediation F-17 phase C.

Scans every file reported by ``git ls-files`` (tracked content only — the same
set a fresh clone receives, so untracked scratch and ignored build output are
out of scope) for REAL personal/device identifiers that must never be committed
to this repository. This complements the regex key/token grep in the CircleCI
security-scan "Check for Secrets" step: that step looks for credential *shapes*; this one
looks for *identity* shapes that leaked into F-17a's audit findings.

Patterns (each reported as ``path:line: pattern: matched-text``):

  apple-udid        Dashed modern UDID ``0000XXXX-XXXXXXXXXXXXXXXX``.
  bare-udid         Undashed UDID-ish token: ``0000`` + 20-21 hex chars
                    (24-25 total — covers both readings of "bare UDID").
                    Reconstructed to dashed form before allowlist lookup.
  mac-address       ``XX:XX:XX:XX:XX:XX`` hardware addresses.
  private-ipv4      IPv4 dotted-quad inside 10/8, 172.16/12 or 192.168/16 —
                    real LAN examples, not TEST-NET
                    (192.0.2.x / 198.51.100.x / 203.0.113.x), link-local
                    (169.254.x) or documentation ranges, which are allowed
                    synthetics already used across the test suite.
  users-path        ``/Users/<name>`` for any account name outside the
                    allowlist — catches real macOS home paths of any owner,
                    not just the names known today.
  residential-address  ``<house number> <Capitalized words> <street suffix>``
                    on a single line (addresses spanning lines are out of
                    scope; street words must be capitalized to limit prose FPs).
  masked-udid       A partly masked dashed UDID (``…`` or ``...`` in the
                    serial) that still shows a real chip prefix and serial
                    digits. The all-zero ``00000000-`` prefix is allowed.
  personal-name     Real personal names as standalone tokens,
                    case-insensitive (AUDIT-07). This file holds NO names: they
                    come only from the PATHCHANGER_PERSONAL_NAMES environment
                    variable (comma- or newline-separated; CI sets it as a
                    hidden project setting) and/or the local file
                    ~/.config/pathchanger/personal-names.txt (one name per
                    line, ``#`` comments), both outside git. A hit, and any
                    other rule's hit whose text contains a listed name, is
                    reported by file name only; the name is never printed.
                    With neither source set the rule is off and the scan
                    prints one line saying so.
  email-address     ``local@domain`` shapes whose domain is outside the
                    allowlist of reserved/public domains.

Allowlists (every entry is a deliberate, documented exemption):

  UDID literals     Exact synthetic fixtures used pervasively in tests
                    (sequential nibbles, all-same-digit, all-zero serials)
                    plus the whole ``00000000-`` prefix family.
  MAC               ``02:00:00:00:00:xx`` — the locally-administered synthetic
                    stand-ins F-17a introduced; ``33:33:``/``01:00:5e``
                    multicast prefixes; ``00:00:00:00:00:00`` and
                    ``ff:ff:ff:ff:ff:ff`` broadcast/reserved values.
  IPv4              ``192.168.1.1`` only — the canonical generic router
                    example permitted by the F-17 brief. Real LAN gateways in
                    other private ranges are NOT exempted.
  /Users names      ``example``, ``test`` (F-17a placeholder accounts),
                    ``shared``, ``guest`` (stock macOS system directories).
  Addresses         ``742 Evergreen Terrace`` (canonical fictional placeholder
                    already in PlaceNameResolver docs), ``123 Main Street`` /
                    ``123 Main St`` (canonical placeholder forms).
  Email domains     Reserved/placeholder domains (example.*, test.com),
                    apple.com (public Apple security contact already in tree),
                    github.com incl. subdomains (public org + noreply identities).
                    ``@Nx.png``-style image-scale suffixes are not emails.

Exemptions:

  * A line containing the marker ``sensitive-data:allow`` is skipped — the
    deliberate, diff-visible escape hatch for future legitimate cases.
  * LINE_EXEMPTIONS below can skip exact file+substring pairs; it is empty
    since AUDIT-07 replaced the one personal negative guard with a generic
    ``/Users/<name>`` check.

This file scans itself like any other tracked file: its pattern sources and
allowlist literals either cannot match (character-class fragments) or are
covered by the allowlists above. Keep real identifiers out of it anyway —
reviewers should still eyeball it like any code.

Exit status: 0 = clean, 1 = unallowlisted hits found, 2 = tool failure
(git or filesystem error — fail closed).
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

# --- Pattern table ---------------------------------------------------------
# Order matters only for report readability; every pattern runs on every line.

UDID_RE = re.compile(r"\b0000[0-9A-Fa-f]{4}-[0-9A-Fa-f]{16}\b")
# Undashed modern UDID: "0000" + 20-21 hex chars (24-25 total). Word
# boundaries keep it from matching inside longer hex runs (SHA-1/SHA-256
# digests, git blob ids) — a standalone 24-25-char run starting 0000 is
# UDID-shaped enough to gate on.
BARE_UDID_RE = re.compile(r"\b0000[0-9A-Fa-f]{20,21}\b")
MAC_RE = re.compile(r"\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b")
IPV4_CANDIDATE_RE = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b")
USERS_PATH_RE = re.compile(r"/Users/([A-Za-z0-9._-]+)")
RESIDENTIAL_RE = re.compile(
    r"\b\d{1,6}\s+"
    r"[A-Z0-9][A-Za-z0-9.'-]*"
    r"(?:\s+[A-Z0-9][A-Za-z0-9.'-]*){0,3}"
    r"\s+(?i:street|st|avenue|ave|boulevard|blvd|road|rd|drive|dr|lane|ln|"
    r"court|ct|place|pl|way|circle|cir|terrace|ter|highway|hwy|parkway|pkwy|"
    r"square|sq|trail|trl|loop|alley|crossing|xing)\b\.?"
)
# A partly masked dashed UDID still leaks the chip prefix and serial digits:
# any visible serial digit before or after the mask (PR 14 review, BL-027).
MASKED_UDID_RE = re.compile(
    r"\b0000[0-9A-Fa-f]{4}-"
    r"(?:[0-9A-Fa-f]{1,15}(?:\u2026|\.{3})[0-9A-Fa-f]{0,15}|(?:\u2026|\.{3})[0-9A-Fa-f]{1,15})"
    r"(?![0-9A-Fa-f])"
)
# Personal names are never stored here (AUDIT-07); see load_personal_names().
PERSONAL_NAMES_ENV = "PATHCHANGER_PERSONAL_NAMES"
PERSONAL_NAMES_FILE = Path.home() / ".config" / "pathchanger" / "personal-names.txt"
# The final domain label must be >=2 letters: real TLDs are alphabetic, and
# this keeps version-constraint shapes like `python@3.13` from matching.
EMAIL_RE = re.compile(
    r"\b[A-Za-z0-9._%+'\[\]-]+@"
    r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b"
)

# --- Allowlists ------------------------------------------------------------
# Exact synthetic UDID fixtures in current tests (sequential nibbles,
# repeated-digit and zero serials — never real hardware values).
UDID_ALLOWED_LITERALS = {
    "00008130-0011223344556677",  # canonical Device fixture, ~90 uses
    "00008130-001234567890ABCD",
    "00008030-001234567890ABCD",
    "00008030-001234567890abcd",
    "00008030-001122334455667A",
    "00008110-001A2B3C4D5E6F70",
    "00008130-1111111111111111",
    "00008130-0000000000000000",
    "00008120-000A1B2C3D4E5F60",
    "00008110-FFFFFFFFFFFFFFFF",
    "00008101-000A11223344CDEF",
}
# Any UDID whose pre-dash prefix is all zeros cannot be a real serial.
UDID_ALLOWED_PREFIXES = ("00000000-",)

MAC_ALLOWED_PREFIXES = (
    "02:00:00:00:00:",  # locally-administered synthetic stand-ins (F-17a)
    "33:33:",           # IPv6 multicast
    "01:00:5e",         # IPv4 multicast
)
MAC_ALLOWED_LITERALS = {"00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff"}

# Only the canonical generic router example is exempt (F-17 brief). Real LAN
# gateways elsewhere in private space still fail.
IPV4_ALLOWED_LITERALS = {"192.168.1.1"}

USERS_ALLOWED_NAMES = {"example", "test", "shared", "guest"}

ADDRESS_ALLOWED_LITERALS = {
    "742 Evergreen Terrace",  # canonical fictional placeholder (in-tree doc)
    "123 Main Street",        # canonical placeholder forms
    "123 Main St",
}

EMAIL_ALLOWED_DOMAINS = {
    "example.com",
    "example.org",
    "example.net",
    "test.com",
    "apple.com",   # public Apple security contact already in tree
    "github.com",  # public org identities + users.noreply.github.com
}

# (repo-relative path, line substring) -> the whole line is exempt.
LINE_EXEMPTIONS: tuple[tuple[str, str], ...] = ()

INLINE_ALLOW_MARKER = "sensitive-data:allow"

PATTERN_NAMES = {
    "udid": "apple-udid",
    "bare_udid": "bare-udid",
    "masked_udid": "masked-udid",
    "mac": "mac-address",
    "ipv4": "private-ipv4",
    "users": "users-path",
    "address": "residential-address",
    "personal": "personal-name",
    "email": "email-address",
}


def _private_ipv4(text: str) -> bool:
    """True for 10/8, 172.16/12, 192.168/16 dotted-quads (brief scope only)."""
    parts = text.split(".")
    try:
        octets = [int(part) for part in parts]
    except ValueError:
        return False
    if len(octets) != 4 or any(octet > 255 for octet in octets):
        return False
    a, b = octets[0], octets[1]
    return a == 10 or (a == 172 and 16 <= b <= 31) or (a == 192 and b == 168)


def _udid_allowed(text: str) -> bool:
    if text in UDID_ALLOWED_LITERALS:
        return True
    return text.startswith(UDID_ALLOWED_PREFIXES)


def _bare_udid_allowed(text: str) -> bool:
    # Reinsert the dash after the 8-char prefix and reuse the dashed allowlist,
    # so an undashed synthetic fixture is exempt exactly when its dashed form is.
    return _udid_allowed(text[:8] + "-" + text[8:])


def _mac_allowed(text: str) -> bool:
    lowered = text.lower()
    if lowered in MAC_ALLOWED_LITERALS:
        return True
    return lowered.startswith(MAC_ALLOWED_PREFIXES)


def _email_allowed(text: str) -> bool:
    domain = text.rsplit("@", 1)[1].lower().rstrip(".")
    # icon_512x512@2x.png style image-scale suffixes are not mailboxes.
    if re.match(r"^\d+x\.", domain):
        return True
    return any(
        domain == allowed or domain.endswith("." + allowed)
        for allowed in EMAIL_ALLOWED_DOMAINS
    )


def _classify(pattern_key: str, match: "re.Match[str]") -> bool:
    """Return True when the match is allowlisted (not a violation)."""
    text = match.group(0)
    if pattern_key == "udid":
        return _udid_allowed(text)
    if pattern_key == "bare_udid":
        return _bare_udid_allowed(text)
    if pattern_key == "masked_udid":
        return text.startswith(UDID_ALLOWED_PREFIXES)
    if pattern_key == "mac":
        return _mac_allowed(text)
    if pattern_key == "ipv4":
        return text in IPV4_ALLOWED_LITERALS or not _private_ipv4(text)
    if pattern_key == "users":
        return match.group(1).lower() in USERS_ALLOWED_NAMES
    if pattern_key == "address":
        return text in ADDRESS_ALLOWED_LITERALS
    if pattern_key == "personal":
        return False  # owner identifiers are never allowlisted inline
    if pattern_key == "email":
        return _email_allowed(text)
    raise AssertionError(f"unknown pattern key {pattern_key!r}")


SCANNERS = (
    ("udid", UDID_RE),
    ("bare_udid", BARE_UDID_RE),
    ("masked_udid", MASKED_UDID_RE),
    ("mac", MAC_RE),
    ("ipv4", IPV4_CANDIDATE_RE),
    ("users", USERS_PATH_RE),
    ("address", RESIDENTIAL_RE),
    ("email", EMAIL_RE),
)


def _line_exempt(path: str, line: str) -> bool:
    if INLINE_ALLOW_MARKER in line:
        return True
    return any(path == exempt_path and needle in line
               for exempt_path, needle in LINE_EXEMPTIONS)


def _tracked_files() -> list[str]:
    result = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "ls-files", "-z"],
        capture_output=True,
    )
    if result.returncode != 0:
        sys.stderr.write(
            "check-sensitive-data: `git ls-files` failed: "
            + result.stderr.decode("utf-8", "replace")
        )
        raise SystemExit(2)
    return [
        name for name in result.stdout.decode("utf-8", "surrogateescape").split("\x00")
        if name
    ]


def load_personal_names(environ, config_path: Path) -> list[str]:
    """Names from the environment variable and/or the local file, deduplicated.

    Neither source is in git. A missing file means "no names from the file";
    an unreadable one fails closed (exit 2) without printing any name.
    """
    candidates = environ.get(PERSONAL_NAMES_ENV, "").replace("\n", ",").split(",")
    try:
        file_text = config_path.read_text(encoding="utf-8")
    except FileNotFoundError:
        file_text = ""
    except (OSError, UnicodeError) as error:
        # A fixed label: the path holds the account name (PR 14 review, BL-026/027).
        sys.stderr.write(
            "check-sensitive-data: cannot read the local personal-names file "
            f"({type(error).__name__})\n"
        )
        raise SystemExit(2)
    candidates += [line for line in file_text.splitlines() if not line.strip().startswith("#")]
    names: list[str] = []
    seen: set[str] = set()
    for candidate in candidates:
        name = _nfc(candidate.strip())
        if name and name.casefold() not in seen:
            seen.add(name.casefold())
            names.append(name)
    return names


def _nfc(text: str) -> str:
    return unicodedata.normalize("NFC", text)


# A word character or a combining mark: a name ends only where neither follows,
# so a decomposed accent cannot hide the boundary (PR 14 review, BL-027).
_NAME_EDGE = r"[\w\u0300-\u036f]"


# Names match by casefold, as load_personal_names deduplicates them: straße and
# STRASSE are one name (PR 14 review round 2). The pattern and the scanned text
# are both NFC, then casefolded; str.casefold folds one code point at a time.
def _fold(text: str) -> str:
    return _nfc(text).casefold()


def personal_name_regex(names: list[str]) -> "re.Pattern[str] | None":
    if not names:
        return None
    alternatives = "|".join(re.escape(_fold(name)) for name in names)
    return re.compile(rf"(?<!{_NAME_EDGE})(?:{alternatives})(?!{_NAME_EDGE})")


def hide_names(text: str, personal_re: "re.Pattern[str] | None") -> str:
    # Folding can change the length (ß -> ss), so each folded character keeps the
    # index of the NFC character it came from, and a hit hides those characters.
    if personal_re is None:
        return text
    nfc = _nfc(text)
    folded: list[str] = []
    origin: list[int] = []
    for index, char in enumerate(nfc):
        piece = char.casefold()
        folded.append(piece)
        origin += [index] * len(piece)
    spans = [(origin[m.start()], origin[m.end() - 1] + 1)
             for m in personal_re.finditer("".join(folded)) if m.end() > m.start()]
    shown, cursor = [], 0
    for start, end in spans:
        if start < cursor:
            continue
        shown.append(nfc[cursor:start] + "<listed name>")
        cursor = end
    return "".join(shown) + nfc[cursor:]


def ci_requires_names(environ) -> bool:
    return environ.get("CI", "").strip().lower() not in ("", "0", "false")


def find_violations(
    paths: list[str],
    root: Path = REPO_ROOT,
    personal_re: "re.Pattern[str] | None" = None,
) -> list[tuple[str, int, str, str]]:
    """Return (path, line_number, pattern_name, matched_text) violations."""
    scanners = SCANNERS + ((("personal", personal_re),) if personal_re else ())
    violations: list[tuple[str, int, str, str]] = []
    for rel_path in paths:
        # A listed name in a tracked path is a hit too (PR 14 review, BL-027).
        if personal_re and personal_re.search(_fold(rel_path)):
            violations.append((rel_path, 0, PATTERN_NAMES["personal"], ""))
        file_path = root / rel_path
        try:
            raw = file_path.read_bytes()
        except OSError as error:
            # The error text holds the absolute path (the account name) and the path
            # may hold a listed name: print the hidden path and the error type only
            # (PR 14 review round 2).
            sys.stderr.write(
                f"check-sensitive-data: cannot read {hide_names(rel_path, personal_re)} "
                f"({type(error).__name__})\n"
            )
            raise SystemExit(2)
        text = raw.decode("utf-8", errors="replace")
        for line_number, line in enumerate(text.splitlines(), start=1):
            if _line_exempt(rel_path, line):
                continue
            for key, regex in scanners:
                subject = _fold(line) if key == "personal" else line
                for match in regex.finditer(subject):
                    if _classify(key, match):
                        continue
                    violations.append(
                        (rel_path, line_number, PATTERN_NAMES[key], match.group(0))
                    )
    return violations


def run(paths: list[str], root: Path, environ, config_path: Path) -> int:
    personal_re = personal_name_regex(load_personal_names(environ, config_path))
    if personal_re is None and ci_requires_names(environ):
        # CI must never report clean without the personal-name rule (PR 14 review, BL-008).
        sys.stderr.write(
            f"check-sensitive-data: CI has no personal-names source; set {PERSONAL_NAMES_ENV}\n"
        )
        raise SystemExit(2)
    if personal_re is None:
        print(
            "check-sensitive-data: personal-name rule is off (set "
            f"{PERSONAL_NAMES_ENV} or create ~/.config/pathchanger/personal-names.txt)"
        )
    violations = find_violations(paths, root, personal_re)

    def shown(path: str) -> str:
        # A listed name in a path is hidden too (PR 14 review, BL-026).
        return hide_names(path, personal_re)

    # No hit prints its matched text: CI logs are public, and the text is the
    # sensitive part (PR 14 review, BL-026). A personal name is reported by file only.
    name_files = sorted({path for path, _, name, _ in violations if name == PATTERN_NAMES["personal"]})
    for path, line_number, pattern_name, _ in violations:
        if pattern_name != PATTERN_NAMES["personal"]:
            print(f"{shown(path)}:{line_number}: {pattern_name}")
    for path in name_files:
        print(f"{shown(path)}: personal-name (file only; the match is not shown)")
    if violations:
        print(
            f"\ncheck-sensitive-data: {len(violations)} unallowlisted "
            "sensitive-data hit(s) in tracked files",
            file=sys.stderr,
        )
        return 1
    print(f"check-sensitive-data: clean ({len(paths)} tracked files scanned)")
    return 0


def main() -> int:
    return run(_tracked_files(), REPO_ROOT, os.environ, PERSONAL_NAMES_FILE)


if __name__ == "__main__":
    raise SystemExit(main())
