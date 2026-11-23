#!/usr/bin/env python3
"""Generate a Sparkle appcast.xml for a PathChanger release (F-01/F-02).

Replaces the previous heredoc appcast in release.yml, which interpolated
``${{ github.event.release.body }}`` directly into shell source and into XML
CDATA — a release-notes injection vector (shell metacharacters executed, CDATA
``]]>`` breakage, malformed XML from an unescaped ``sparkle:edSignature``).

Design:

  * ALL untrusted text arrives via environment variables (RELEASE_NOTES,
    SIGNATURE), never interpolated into shell source by the workflow.
  * Structured fields (version, build, tag, repo, paths) arrive as argv and are
    validated against strict allowlist regexes BEFORE touching XML — an
    attribute-breakout attempt like ``1.0.0" onload="x`` is rejected, not
    escaped-and-emitted.
  * The RSS document is built with xml.etree.ElementTree. Release notes are
    emitted as ordinary escaped text: ``&``, ``<`` and ``>`` (including any
    ``]]>`` sequence, which is legal XML character data) are entity-encoded by
    the serializer, so the parsed result Sparkle receives is byte-identical to
    the release body. No shell is involved anywhere in this script.
  * The Sparkle signature must be a single base64 Ed25519 signature (64 bytes
    decoded). Anything else — including raw ``sign_update`` stdout — is
    rejected fail-closed.
  * After writing, the file is re-parsed and the enclosure signature attribute
    is re-validated, so a malformed appcast can never reach the upload step.

Environment:
    RELEASE_NOTES   Raw GitHub release body (may be empty).
    SIGNATURE       Base64 Ed25519 update signature (required).

Usage:
    python3 scripts/gen_appcast.py \
        --version 1.2.3 --build 42 \
        --dmg-path build/PathChanger-1.2.3.dmg \
        --repo abyssbugg/PathChanger --tag v1.2.3 \
        --output build/appcast.xml
"""

from __future__ import annotations

import argparse
import base64
import binascii
import os
import re
import sys
import xml.etree.ElementTree as ET
from email.utils import formatdate
from pathlib import Path

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE_NS)

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
BUILD_RE = re.compile(r"^[0-9]+$")
TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
# Base64 alphabet; Sparkle edSignature is an Ed25519 signature = 64 bytes,
# which base64-encodes to 88 characters ending in '=='.
SIGNATURE_B64_RE = re.compile(r"^[A-Za-z0-9+/]+={0,2}$")
ED25519_SIGNATURE_BYTES = 64
MIN_SYSTEM_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+$")


class AppcastError(Exception):
    """Fail-closed generation/validation error."""


def _require_regex(value: str, pattern: re.Pattern, label: str) -> str:
    if not pattern.match(value):
        raise AppcastError(f"{label} failed validation: {value!r}")
    return value


def validate_signature(signature: str) -> str:
    """Return the signature iff it is a single base64 Ed25519 signature."""
    candidate = signature.strip()
    if not candidate:
        raise AppcastError("SIGNATURE is empty; refusing to emit an unsigned appcast")
    if not SIGNATURE_B64_RE.match(candidate):
        raise AppcastError(
            "SIGNATURE is not a single base64 value "
            "(raw sign_update output or injected text is not accepted)"
        )
    try:
        decoded = base64.b64decode(candidate, validate=True)
    except (binascii.Error, ValueError) as error:
        raise AppcastError(f"SIGNATURE is not valid base64: {error}") from error
    if len(decoded) != ED25519_SIGNATURE_BYTES:
        raise AppcastError(
            f"SIGNATURE decodes to {len(decoded)} bytes; expected "
            f"{ED25519_SIGNATURE_BYTES} (Ed25519)"
        )
    return candidate


def build_appcast(
    *,
    version: str,
    build: str,
    dmg_size: int,
    repo: str,
    tag: str,
    signature: str,
    release_notes: str,
    min_system_version: str = "14.0",
    pub_date: str | None = None,
) -> bytes:
    """Build the appcast XML document and return it encoded as UTF-8."""
    _require_regex(version, VERSION_RE, "--version")
    _require_regex(build, BUILD_RE, "--build")
    _require_regex(repo, REPO_RE, "--repo")
    _require_regex(tag, TAG_RE, "--tag")
    _require_regex(min_system_version, MIN_SYSTEM_VERSION_RE, "--min-system-version")
    signature = validate_signature(signature)
    if dmg_size <= 0:
        raise AppcastError(f"--dmg-path size must be positive, got {dmg_size}")

    notes = release_notes if release_notes.strip() else "(No release notes provided.)"
    download_url = (
        f"https://github.com/{repo}/releases/download/{tag}/"
        f"PathChanger-{version}.dmg"
    )
    channel_link = f"https://github.com/{repo}"

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "PathChanger Updates"
    ET.SubElement(channel, "link").text = channel_link
    ET.SubElement(channel, "description").text = "Most recent updates to PathChanger"
    ET.SubElement(channel, "language").text = "en"

    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Version {version}"
    ET.SubElement(item, "pubDate").text = pub_date or formatdate(localtime=True)
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_system_version
    ET.SubElement(item, "description").text = notes

    enclosure = ET.SubElement(item, "enclosure")
    enclosure.set("url", download_url)
    enclosure.set(f"{{{SPARKLE_NS}}}version", build)
    enclosure.set(f"{{{SPARKLE_NS}}}shortVersionString", version)
    enclosure.set("length", str(dmg_size))
    enclosure.set("type", "application/octet-stream")
    enclosure.set(f"{{{SPARKLE_NS}}}edSignature", signature)

    ET.indent(rss, space="  ")
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True)


def verify_appcast(path: Path) -> None:
    """Re-parse the written appcast and re-validate the signature attribute."""
    try:
        tree = ET.parse(path)
    except ET.ParseError as error:
        raise AppcastError(f"generated appcast is not well-formed XML: {error}") from error
    root = tree.getroot()
    if root.tag != "rss":
        raise AppcastError(f"generated appcast root is {root.tag!r}, expected 'rss'")
    # edSignature is an ATTRIBUTE on <enclosure>, not an element — find it there.
    enclosure = root.find(".//enclosure")
    if enclosure is None:
        raise AppcastError("generated appcast has no <enclosure> element")
    attr = enclosure.get(f"{{{SPARKLE_NS}}}edSignature")
    if attr is None:
        raise AppcastError("generated appcast enclosure lacks sparkle:edSignature")
    # Re-validate: exactly one base64 Ed25519 value.
    validate_signature(attr)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate a Sparkle appcast.xml")
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--dmg-path", required=True, type=Path)
    parser.add_argument("--repo", required=True, help="owner/name")
    parser.add_argument("--tag", required=True, help="release tag, e.g. v1.2.3")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--min-system-version", default="14.0")
    args = parser.parse_args(argv)

    try:
        if not args.dmg_path.is_file():
            raise AppcastError(f"DMG not found: {args.dmg_path}")
        dmg_size = args.dmg_path.stat().st_size

        signature = os.environ.get("SIGNATURE", "")
        release_notes = os.environ.get("RELEASE_NOTES", "")

        document = build_appcast(
            version=args.version,
            build=args.build,
            dmg_size=dmg_size,
            repo=args.repo,
            tag=args.tag,
            signature=signature,
            release_notes=release_notes,
            min_system_version=args.min_system_version,
        )
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_bytes(document)
        verify_appcast(args.output)
    except AppcastError as error:
        print(f"gen_appcast: FAIL: {error}", file=sys.stderr)
        return 1

    print(f"gen_appcast: wrote {args.output} ({len(document)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
