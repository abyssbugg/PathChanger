#!/usr/bin/env python3
"""Refuse a Sparkle build number that is not newer than every published one (P1-1).

Sparkle offers an update only when the appcast's build number (``sparkle:version``)
is greater than the installed app's ``CFBundleVersion``. A release that reuses or
lowers the build number is silently never offered, or is offered as a downgrade.
This check runs in the release workflow before anything is built or signed.

What "published" means here:

  * The app's feed (``SUFeedURL``) is ``releases/latest/download/appcast.xml``.
    The workflow runs on ``release: published``, so by then "latest" already
    points at the new release, which has no appcast yet. The feed URL therefore
    cannot be read at this point. Instead the check lists every release through
    the GitHub API and reads the ``appcast.xml`` asset of each one except the
    release being built (a re-run of the same release is not a reuse) and drafts
    (never served).
  * Each appcast item's build is read from both the ``<sparkle:version>`` element
    and the enclosure's ``sparkle:version`` attribute. They must agree, and each
    must be a whole number.

Fail closed:

  * Any fetch error, non-200 response, malformed JSON or malformed appcast fails
    the check, with or without ``--allow-first-release``.
  * ``--allow-first-release`` passes only when the complete release listing
    succeeded and no other release carries an ``appcast.xml`` asset, and it is
    refused once any appcast has been published.
  * ``SUFeedURL`` in Info.plist must be this repository's release feed; any other
    feed is one this check cannot read.

Usage (release workflow):
    GH_TOKEN=... python3 scripts/check_sparkle_build.py \\
        --repo owner/name --current-tag v1.2.3 --build 42 \\
        --info-plist Resources/Info.plist [--allow-first-release]
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
BUILD_RE = re.compile(r"[0-9]+")
REPO_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
PAGE_SIZE = 100
MAX_PAGES = 50
MAX_BODY_BYTES = 5 * 1024 * 1024
JSON_ACCEPT = "application/vnd.github+json"
ASSET_ACCEPT = "application/octet-stream"

# fetch(url, accept) -> (HTTP status, body). Network failures raise OSError.
Fetch = Callable[[str, str], Tuple[int, bytes]]


class CheckError(Exception):
    """Fail-closed check error."""


def parse_builds(data: bytes, source: str) -> List[int]:
    """Return the build number of every item in an appcast, or raise."""
    try:
        root = ET.fromstring(data)
    except ET.ParseError as error:
        raise CheckError(f"{source}: appcast is not well-formed XML: {error}") from error
    if root.tag != "rss":
        raise CheckError(f"{source}: appcast root is {root.tag!r}, expected 'rss'")
    channel = root.find("channel")
    if channel is None:
        raise CheckError(f"{source}: appcast has no <channel>")
    items = channel.findall("item")
    if not items:
        raise CheckError(f"{source}: appcast has no items")
    builds = []
    for index, item in enumerate(items, start=1):
        values = []
        element = item.find(f"{{{SPARKLE_NS}}}version")
        if element is not None:
            values.append(("element", (element.text or "").strip()))
        for enclosure in item.findall("enclosure"):
            attribute = enclosure.get(f"{{{SPARKLE_NS}}}version")
            if attribute is not None:
                values.append(("enclosure attribute", attribute.strip()))
        if not values:
            raise CheckError(f"{source}: item {index} has no sparkle:version")
        for kind, value in values:
            if not BUILD_RE.fullmatch(value):
                raise CheckError(
                    f"{source}: item {index} {kind} sparkle:version {value!r} "
                    "is not a whole number"
                )
        numbers = {int(value) for _, value in values}
        if len(numbers) != 1:
            raise CheckError(
                f"{source}: item {index} sparkle:version element and enclosure "
                f"attribute disagree: {sorted(numbers)}"
            )
        builds.append(numbers.pop())
    return builds


def _get(fetch: Fetch, url: str, accept: str, what: str) -> bytes:
    try:
        status, body = fetch(url, accept)
    except OSError as error:
        raise CheckError(f"could not fetch {what} ({url}): {error}") from error
    if status != 200:
        raise CheckError(f"{what} ({url}) returned HTTP {status}")
    if len(body) > MAX_BODY_BYTES:
        raise CheckError(f"{what} ({url}) is larger than {MAX_BODY_BYTES} bytes")
    return body


def is_personal_tag(tag: str) -> bool:
    return "-personal." in tag or tag == "personal-feed"


def collect_published(
    repo: str,
    current_tag: str,
    fetch: Fetch,
    api: str,
    channel: str = "production",
) -> Tuple[Dict[str, List[int]], List[str]]:
    """Return {tag: builds} for every other release's appcast in ``channel``, and tags without one."""
    published: Dict[str, List[int]] = {}
    without_appcast: List[str] = []
    asset_prefix = f"{api}/repos/{repo}/releases/assets/"
    for page in range(1, MAX_PAGES + 1):
        url = f"{api}/repos/{repo}/releases?per_page={PAGE_SIZE}&page={page}"
        body = _get(fetch, url, JSON_ACCEPT, "release listing")
        try:
            releases = json.loads(body)
        except ValueError as error:
            raise CheckError(f"release listing page {page} is not JSON: {error}") from error
        if not isinstance(releases, list):
            raise CheckError(f"release listing page {page} is not a JSON array")
        if not releases:
            return published, without_appcast
        for release in releases:
            if not isinstance(release, dict):
                raise CheckError(f"release listing page {page} has a non-object entry")
            tag = release.get("tag_name")
            draft = release.get("draft")
            prerelease = release.get("prerelease", False)
            assets = release.get("assets")
            if (
                not isinstance(tag, str)
                or not isinstance(draft, bool)
                or not isinstance(prerelease, bool)
                or not isinstance(assets, list)
            ):
                raise CheckError(f"release listing page {page} has a malformed release entry")
            if tag == current_tag or draft:
                continue
            if channel == "production":
                if prerelease or is_personal_tag(tag):
                    continue
            elif channel == "personal":
                if not prerelease or not is_personal_tag(tag):
                    continue
            else:
                raise CheckError(f"unsupported channel {channel!r}")
            appcasts = [a for a in assets if isinstance(a, dict) and a.get("name") == "appcast.xml"]
            if not appcasts:
                without_appcast.append(tag)
                continue
            asset_url = appcasts[0].get("url")
            if not isinstance(asset_url, str) or not asset_url.startswith(asset_prefix):
                raise CheckError(f"release {tag}: unexpected asset URL {asset_url!r}")
            data = _get(fetch, asset_url, ASSET_ACCEPT, f"appcast.xml of {tag}")
            published[tag] = parse_builds(data, f"appcast.xml of {tag}")
    raise CheckError(f"release listing has more than {MAX_PAGES} pages; refusing to guess")


def decide(build: str, published: Dict[str, List[int]], allow_first_release: bool) -> str:
    """Return an OK message, or raise CheckError."""
    if not BUILD_RE.fullmatch(build) or int(build) <= 0:
        raise CheckError(f"build {build!r} is not a positive whole number")
    number = int(build)
    if not published:
        if allow_first_release:
            return f"OK: first release, build {number}; no published appcast exists"
        raise CheckError(
            "no published appcast was found; if this is the first release, "
            "pass --allow-first-release"
        )
    if allow_first_release:
        raise CheckError(
            "--allow-first-release was given but published appcasts exist: "
            + ", ".join(sorted(published))
        )
    for tag, builds in sorted(published.items()):
        if number in builds:
            raise CheckError(f"build {number} is already published by {tag}")
    highest, highest_tag = max((max(builds), tag) for tag, builds in published.items())
    if number <= highest:
        raise CheckError(
            f"build {number} is not greater than the highest published build "
            f"{highest} ({highest_tag})"
        )
    return f"OK: build {number} > highest published build {highest} ({highest_tag})"


def check_feed_url(info_plist: Path, repo: str, channel: str = "production") -> None:
    try:
        with info_plist.open("rb") as handle:
            feed = plistlib.load(handle).get("SUFeedURL")
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise CheckError(f"cannot read {info_plist}: {error}") from error
    prod_expected = f"https://github.com/{repo}/releases/latest/download/appcast.xml"
    personal_expected = f"https://github.com/{repo}/releases/download/personal-feed/appcast.xml"
    if channel == "production":
        if feed != prod_expected:
            raise CheckError(
                f"SUFeedURL is {feed!r}, expected {prod_expected!r}; this check reads only "
                "this repository's release appcasts"
            )
    elif channel == "personal":
        if feed not in (prod_expected, personal_expected):
            raise CheckError(
                f"SUFeedURL is {feed!r}, expected {personal_expected!r} (or source {prod_expected!r})"
            )
    else:
        raise CheckError(f"unsupported channel {channel!r}")


def http_fetch(token: Optional[str]) -> Fetch:
    def fetch(url: str, accept: str) -> Tuple[int, bytes]:
        request = urllib.request.Request(
            url,
            headers={
                "Accept": accept,
                "User-Agent": "pathchanger-release-check",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        if token:
            # Not forwarded on the asset download's redirect to storage.
            request.add_unredirected_header("Authorization", f"Bearer {token}")
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return response.status, response.read(MAX_BODY_BYTES + 1)
        except urllib.error.HTTPError as error:
            return error.code, b""
    return fetch


def main(argv: Optional[List[str]] = None, fetch: Optional[Fetch] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True, help="owner/name")
    parser.add_argument("--current-tag", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--info-plist", required=True, type=Path)
    parser.add_argument("--channel", choices=("production", "personal"), default="production")
    parser.add_argument("--allow-first-release", action="store_true")
    args = parser.parse_args(argv)

    try:
        if not REPO_RE.fullmatch(args.repo):
            raise CheckError(f"--repo {args.repo!r} is not owner/name")
        check_feed_url(args.info_plist, args.repo, channel=args.channel)
        api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
        published, without_appcast = collect_published(
            args.repo, args.current_tag, fetch or http_fetch(token), api, channel=args.channel
        )
        for tag in without_appcast:
            print(f"check_sparkle_build: note: release {tag} has no appcast.xml asset")
        message = decide(args.build, published, args.allow_first_release)
    except CheckError as error:
        print(f"check_sparkle_build: FAIL: {error}", file=sys.stderr)
        return 1
    print(f"check_sparkle_build: {message}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
