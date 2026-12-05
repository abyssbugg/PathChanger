#!/usr/bin/env python3
"""Hostile-fixture tests for scripts/gen_appcast.py (F-01/F-02 evidence).

Run: python3 scripts/test_gen_appcast.py

Proves, against the real CLI contract the release workflow uses:

  * Release notes containing shell metacharacters (``$(...)``, backticks),
    quotes, newlines, ``]]>``, and XML metacharacters produce well-formed XML
    whose parsed description is byte-identical to the input — and execute
    nothing (a ``$(touch ...)`` payload leaves no file behind).
  * Structured fields (version, tag, repo, signature) are validated fail-closed:
    attribute-breakout attempts are rejected, not escaped-and-emitted.
  * The Sparkle signature must be a single base64 Ed25519 value; raw
    ``sign_update`` stdout is rejected.
  * The written appcast re-parses and its ``sparkle:edSignature`` attribute is a
    single base64 value decoding to 64 bytes.
"""

from __future__ import annotations

import base64
import os
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GEN_APCAST = ROOT / "scripts" / "gen_appcast.py"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"

# A structurally valid Ed25519 signature: 64 bytes -> 88-char base64 ending '=='.
VALID_SIGNATURE = base64.b64encode(bytes(range(64))).decode("ascii")

PASS_COUNT = 0
FAIL_COUNT = 0


def report(ok: bool, name: str, detail: str = "") -> None:
    global PASS_COUNT, FAIL_COUNT
    if ok:
        PASS_COUNT += 1
        print(f"PASS: {name}")
    else:
        FAIL_COUNT += 1
        print(f"FAIL: {name} {detail}")


def run_gen(tmp: Path, *, notes: str, signature: str = VALID_SIGNATURE,
            version: str = "1.2.3", build: str = "42", tag: str = "v1.2.3",
            repo: str = "abyssbugg/PathChanger", extra_args: list[str] | None = None) -> subprocess.CompletedProcess:
    dmg = tmp / "PathChanger-1.2.3.dmg"
    dmg.write_bytes(b"fake-dmg-payload")
    out = tmp / "appcast.xml"
    env = dict(os.environ)
    env["RELEASE_NOTES"] = notes
    env["SIGNATURE"] = signature
    cmd = [
        sys.executable, str(GEN_APCAST),
        "--version", version,
        "--build", build,
        "--dmg-path", str(dmg),
        "--repo", repo,
        "--tag", tag,
        "--output", str(out),
    ]
    if extra_args:
        cmd.extend(extra_args)
    return subprocess.run(cmd, env=env, capture_output=True, text=True), out


def parse(path: Path) -> ET.Element:
    return ET.parse(path).getroot()


def description_text(root: ET.Element) -> str:
    item = root.find(".//item")
    assert item is not None, "no <item> in appcast"
    desc = item.find("description")
    assert desc is not None and desc.text is not None, "no <description> text"
    return desc.text


def enclosure_sig(root: ET.Element) -> str | None:
    enc = root.find(".//enclosure")
    assert enc is not None, "no <enclosure>"
    return enc.get(f"{{{SPARKLE_NS}}}edSignature")


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # --- 1. Hostile release notes: shell + XML metacharacters ----------
        pwn = tmp / "pwned-by-shell"
        hostile_notes = (
            "## What's Changed\n"
            "- Fix `$(touch " + str(pwn) + ")` injection\n"
            "- Backtick `id` and $(whoami) must stay literal\n"
            "- Quotes: \"double\" 'single' `back`\n"
            "- CDATA break: ]]> and ]]]]><![CDATA[> tricks\n"
            "- XML metachars: <b>bold</b> & <tag attr=\"x\"> &amp; entities\n"
            "- <script>alert('xss')</script>\n"
            "Line with\ttab\ttabs"
        )
        result, out = run_gen(tmp, notes=hostile_notes)
        report(result.returncode == 0, "hostile notes: generator exits 0",
               result.stderr.strip())
        if result.returncode == 0 and out.is_file():
            try:
                root = parse(out)
                ok_xml = True
            except ET.ParseError as error:
                ok_xml = False
                root = None
                detail = str(error)
            report(ok_xml, "hostile notes: appcast is well-formed XML",
                   detail if not ok_xml else "")
            if ok_xml:
                report(description_text(root) == hostile_notes,
                       "hostile notes: description round-trips byte-identical")
                sig = enclosure_sig(root)
                report(
                    sig == VALID_SIGNATURE,
                    "hostile notes: edSignature attribute is the exact signature",
                    repr(sig),
                )
        report(not pwn.exists(),
               "hostile notes: $(touch ...) executed nothing")

        # --- 2. Empty release notes still produce valid appcast ------------
        sub = tmp / "empty"
        sub.mkdir(exist_ok=True)
        result, out = run_gen(sub, notes="   \n  ")
        ok = result.returncode == 0 and out.is_file()
        report(ok, "empty notes: generator exits 0", result.stderr.strip())
        if ok:
            root = parse(out)
            report(bool(description_text(root).strip()),
                   "empty notes: placeholder description emitted")

        # --- 3. Structured-field injection rejected fail-closed ------------
        cases = [
            ("version attribute breakout", {"version": '1.2.3" onload="alert(1)'}, {}),
            ("version non-semver", {"version": "latest"}, {}),
            ("build non-numeric", {"build": "1; rm -rf /"}, {}),
            ("tag path traversal", {"tag": "../../etc/passwd"}, {}),
            ("repo not owner/name", {"repo": "a/b/c"}, {}),
            ("signature quote injection", {"signature": 'abc" onload="x'}, {}),
            ("signature raw sign_update output",
             {"signature": 'sparkle:edSignature="AAAA" length="123"'}, {}),
            ("signature too short", {"signature": base64.b64encode(b"short").decode()}, {}),
        ]
        for name, overrides, _ in cases:
            sub = tmp / ("case-" + str(abs(hash(name))))
            sub.mkdir(exist_ok=True)
            kwargs = dict(notes="ok")
            kwargs.update(overrides)
            result, out = run_gen(sub, **kwargs)
            report(
                result.returncode != 0 and (not out.is_file() or out.read_bytes() == b""),
                f"reject: {name}",
                f"rc={result.returncode} stderr={result.stderr.strip()[:120]}",
            )

        # --- 4. Signature must decode to exactly 64 bytes -------------------
        sub = tmp / "sig63"
        sub.mkdir(exist_ok=True)
        sig63 = base64.b64encode(bytes(range(63))).decode()
        result, _ = run_gen(sub, notes="x", signature=sig63)
        report(result.returncode != 0, "reject: 63-byte signature")

        # --- 5. Valid run: full document shape ------------------------------
        sub = tmp / "valid"
        sub.mkdir(exist_ok=True)
        result, out = run_gen(sub, notes="# Notes\n- item\n")
        report(result.returncode == 0, "valid: generator exits 0", result.stderr.strip())
        if result.returncode == 0:
            root = parse(out)
            report(root.tag == "rss", "valid: root element is <rss>")
            enc = root.find(".//enclosure")
            assert enc is not None
            report(
                enc.get("url", "").endswith(
                    "/releases/download/v1.2.3/PathChanger-1.2.3.dmg"
                ),
                "valid: enclosure URL targets the release DMG",
                enc.get("url", ""),
            )
            report(enc.get("length") == str((sub / "PathChanger-1.2.3.dmg").stat().st_size),
                   "valid: enclosure length matches DMG size")
            report(enclosure_sig(root) == VALID_SIGNATURE,
                   "valid: edSignature present and exact")

    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


if __name__ == "__main__":
    raise SystemExit(main())
