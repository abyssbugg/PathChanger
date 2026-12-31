#!/usr/bin/env python3
"""Tests for scripts/check_sparkle_build.py (P1-1).

Run: python3 scripts/test_check_sparkle_build.py

No network: every GitHub response is a fixture handed to ``main(fetch=...)``.
Also checks statically that release.yml runs the check before anything is built
or signed, and that CI runs the release scripts' tests.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_SPEC = importlib.util.spec_from_file_location(
    "check_sparkle_build", ROOT / "scripts" / "check_sparkle_build.py"
)
check = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(check)

API = "https://api.github.com"
REPO = "abyssbugg/PathChanger"
FEED = f"https://github.com/{REPO}/releases/latest/download/appcast.xml"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"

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


def appcast(*items: tuple) -> bytes:
    """Each item is (element build or None, enclosure attribute build or None)."""
    parts = []
    for element, attribute in items:
        inner = f"<sparkle:version>{element}</sparkle:version>" if element is not None else ""
        attr = f' sparkle:version="{attribute}"' if attribute is not None else ""
        inner += f'<enclosure url="https://example.invalid/a.dmg"{attr} length="1"/>'
        parts.append(f"<item><title>x</title>{inner}</item>")
    return (
        f'<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="{NS}">'
        f"<channel><title>t</title>{''.join(parts)}</channel></rss>"
    ).encode()


class Fake:
    """Serves fixture responses by URL; anything else is a network error."""

    def __init__(self) -> None:
        self.responses: dict = {}
        self.calls: list = []

    def __call__(self, url: str, accept: str):
        self.calls.append((url, accept))
        response = self.responses.get(url)
        if response is None:
            raise OSError(f"unexpected url {url}")
        if isinstance(response, Exception):
            raise response
        return response


def page_url(page: int) -> str:
    return f"{API}/repos/{REPO}/releases?per_page=100&page={page}"


def asset_url(asset_id: int) -> str:
    return f"{API}/repos/{REPO}/releases/assets/{asset_id}"


def github(*pages: list) -> Fake:
    """pages: lists of (tag, appcast bytes | None | (status, body), draft[, prerelease])."""
    fake = Fake()
    asset_id = 100
    for number, page in enumerate(pages, start=1):
        releases = []
        for entry in page:
            tag, body, draft = entry[0], entry[1], entry[2]
            prerelease = entry[3] if len(entry) > 3 else False
            assets = [{"name": f"PathChanger-{tag}.dmg", "url": asset_url(asset_id + 1)}]
            if body is not None:
                asset_id += 2
                assets.append({"name": "appcast.xml", "url": asset_url(asset_id)})
                fake.responses[asset_url(asset_id)] = body if isinstance(body, tuple) else (200, body)
            releases.append({"tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": assets})
        fake.responses[page_url(number)] = (200, json.dumps(releases).encode())
    fake.responses[page_url(len(pages) + 1)] = (200, b"[]")
    return fake


def rel(tag: str, body, draft: bool = False, prerelease: bool = False) -> tuple:
    return (tag, body, draft, prerelease)


def run(
    fake,
    build: str,
    *,
    allow: bool = False,
    tag: str = "v9.0.0",
    feed: str = FEED,
    channel: str = "production",
):
    with tempfile.TemporaryDirectory() as tmp:
        plist = Path(tmp) / "Info.plist"
        plist.write_bytes(plistlib.dumps({"SUFeedURL": feed, "CFBundleVersion": build}))
        argv = [
            "--repo", REPO,
            "--channel", channel,
            "--current-tag", tag,
            "--build", build,
            "--info-plist", str(plist),
        ]
        if allow:
            argv.append("--allow-first-release")
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                rc = check.main(argv, fetch=fake)
            except Exception as error:  # a crash is a failed check, never a pass
                rc = -1
                err.write(f"CRASH: {error!r}")
    return rc, out.getvalue(), err.getvalue()


def expect(name: str, result, ok: bool, needle: str) -> None:
    rc, out, err = result
    text = out if ok else err
    report((rc == 0) == ok and needle in text, name, f"rc={rc} out={out!r} err={err!r}")


def two_releases() -> Fake:
    return github([rel("v1.1.0", appcast(("7", "7"))), rel("v1.0.0", appcast(("5", "5")))])


def step_block(text: str, name: str) -> str:
    start = text.find(f"    - name: {name}\n")
    if start < 0:
        return ""
    end = text.find("\n    - name: ", start + 1)
    return text[start:] if end < 0 else text[start:end]


def static_checks() -> None:
    release = (ROOT / ".github" / "workflows" / "release.yml").read_text()
    names = [line.strip()[len("- name: "):] for line in release.splitlines()
             if line.startswith("    - name: ")]
    step = "Check Build Against Published Appcasts"
    report(step in names, "release.yml: has the published-appcast build check step")
    if step in names:
        at = names.index(step)
        report(names.index("Validate Release Inputs") < at, "release.yml: check runs after the version is read")
        later = ["Import Developer ID Certificate", "Build Release", "Generate Appcast", "Upload Release Assets"]
        report(all(at < names.index(n) for n in later if n in names) and all(n in names for n in later),
               "release.yml: check runs before signing, building, generating and uploading")
    block = step_block(release, step)
    run_part = block.split("      run: |", 1)[1] if "      run: |" in block else ""
    report("python3 scripts/check_sparkle_build.py" in run_part
           and '--repo "$GITHUB_REPOSITORY"' in run_part
           and '--current-tag "$GITHUB_REF_NAME"' in run_part
           and '--build "$BUILD"' in run_part
           and "--info-plist Resources/Info.plist" in run_part,
           "release.yml: check reads the published releases for this tag and build")
    report(bool(run_part.strip()) and "${{" not in run_part and "appcast.xml" not in run_part,
           "release.yml: check script source has no expression interpolation and no local appcast")
    report("GH_TOKEN: ${{ github.token }}" in block
           and "BUILD: ${{ steps.version.outputs.build }}" in block
           and "ALLOW_FIRST_RELEASE: ${{ vars.SPARKLE_ALLOW_FIRST_RELEASE }}" in block,
           "release.yml: inputs reach the check through env")
    ci = (ROOT / ".circleci" / "config.yml").read_text()
    python_tests = re.search(r"(?m)^\s+name: Python Tests\n\s+command: (.*)$", ci)
    report(bool(python_tests) and python_tests.group(1).strip() == "scripts/run-python-tests.sh",
           "CircleCI: runs every Python test")
    runner = ROOT / "scripts" / "run-python-tests.sh"
    listed = subprocess.run(["bash", str(runner), "--list"], cwd=ROOT, capture_output=True, text=True)
    on_disk = sorted(str(p.relative_to(ROOT)) for pattern in ("scripts/test_*.py", "Tests/python/test_*.py")
                     for p in ROOT.glob(pattern))
    report(listed.returncode == 0 and sorted(listed.stdout.split()) == on_disk
           and "scripts/test_check_sparkle_build.py" in on_disk,
           "run-python-tests.sh: runs every Python test file", f"listed={listed.stdout.split()} on_disk={on_disk}")

def main() -> int:
    # Ordering.
    fake = two_releases()
    expect("increasing build passes", run(fake, "8"), True, "highest published build 7 (v1.1.0)")
    asset_calls = [accept for url, accept in fake.calls if "/assets/" in url]
    report(len(asset_calls) == 2 and all(accept == "application/octet-stream" for accept in asset_calls),
           "both appcast assets are downloaded as octet-stream", repr(fake.calls))
    expect("reused build is refused", run(two_releases(), "7"), False, "already published by v1.1.0")
    expect("reused older build is refused", run(two_releases(), "5"), False, "already published by v1.0.0")
    expect("lower unused build is refused", run(two_releases(), "6"), False,
           "not greater than the highest published build 7 (v1.1.0)")

    # Both places a build can live.
    expect("element-only appcast counts", run(github([rel("v1.0.0", appcast(("50", None)))]), "42"), False,
           "not greater than the highest published build 50")
    expect("attribute-only appcast counts", run(github([rel("v1.0.0", appcast((None, "50")))]), "42"), False,
           "not greater than the highest published build 50")
    expect("element and attribute must agree", run(github([rel("v1.0.0", appcast(("5", "6")))]), "9"), False,
           "disagree")
    expect("every item counts", run(github([rel("v1.0.0", appcast(("3", "3"), ("9", "9")))]), "9"), False,
           "already published by v1.0.0")
    expect("newer than every item passes", run(github([rel("v1.0.0", appcast(("3", "3"), ("9", "9")))]), "10"),
           True, "highest published build 9")

    # Fail closed on bad appcasts.
    broken = github([rel("v1.1.0", b"<rss><channel><item>"), rel("v1.0.0", appcast(("3", "3")))])
    expect("malformed appcast fails", run(broken, "9"), False, "not well-formed")
    expect("non-numeric published build fails", run(github([rel("v1.0.0", appcast(("1.2", "1.2")))]), "9"), False,
           "is not a whole number")
    expect("item without a build fails", run(github([rel("v1.0.0", appcast((None, None)))]), "9"), False,
           "has no sparkle:version")
    empty = github([rel("v1.0.0", f'<rss xmlns:sparkle="{NS}"><channel/></rss>'.encode())])
    expect("appcast without items fails", run(empty, "9"), False, "has no items")
    expect("non-rss appcast fails", run(github([rel("v1.0.0", b"<feed/>")]), "9"), False, "expected 'rss'")

    # What is compared.
    paged = github([rel("v1.0.0", appcast(("3", "3")))], [rel("v0.9.0", appcast(("20", "20")))])
    expect("later listing pages count", run(paged, "15"), False, "highest published build 20 (v0.9.0)")
    rerun = github([rel("v9.0.0", appcast(("8", "8"))), rel("v1.1.0", appcast(("7", "7")))])
    expect("this release's own appcast is not a reuse (re-run)", run(rerun, "8"), True, "highest published build 7")
    drafts = github([rel("v2.0.0", appcast(("99", "99")), draft=True), rel("v1.1.0", appcast(("7", "7")))])
    expect("drafts are not published", run(drafts, "8"), True, "highest published build 7")
    no_cast = github([rel("v1.2.0", None), rel("v1.1.0", appcast(("7", "7")))])
    expect("release without appcast is noted and skipped", run(no_cast, "8"), True,
           "release v1.2.0 has no appcast.xml asset")

    # First release.
    expect("first release passes with the flag", run(github([]), "1", allow=True), True, "first release")
    expect("first release needs the flag", run(github([]), "1"), False, "pass --allow-first-release")
    expect("releases without any appcast count as first", run(github([rel("v0.1.0", None)]), "1", allow=True),
           True, "first release")
    expect("flag is refused once an appcast exists", run(two_releases(), "8", allow=True), False,
           "--allow-first-release was given but published appcasts exist")

    # Fail closed on fetch errors, with or without the flag.
    for label, response in (("HTTP 404", (404, b"")), ("HTTP 500", (500, b""))):
        fake = Fake()
        fake.responses[page_url(1)] = response
        expect(f"listing {label} fails even with the flag", run(fake, "1", allow=True), False, label)
    fake = Fake()
    fake.responses[page_url(1)] = OSError("timed out")
    expect("listing network error fails even with the flag", run(fake, "1", allow=True), False, "could not fetch")
    for label, body, needle in (("invalid JSON", b"{", "is not JSON"), ("non-array JSON", b"{}", "not a JSON array"),
                                ("malformed entry", b'[{"tag_name": 1}]', "malformed release entry"),
                                ("missing prerelease field", b'[{"tag_name": "v1.0.0", "draft": false, "assets": []}]', "malformed release entry")):
        fake = Fake()
        fake.responses[page_url(1)] = (200, body)
        expect(f"listing {label} fails", run(fake, "1", allow=True), False, needle)
    expect("appcast download 404 fails", run(github([rel("v1.0.0", (404, b""))]), "9"), False, "returned HTTP 404")
    expect("appcast download network error fails",
           run(_asset_error(), "9"), False, "could not fetch")
    foreign = github([])
    foreign.responses[page_url(1)] = (200, json.dumps([{"tag_name": "v1.0.0", "draft": False, "prerelease": False, "assets": [
        {"name": "appcast.xml", "url": "https://evil.invalid/appcast.xml"}]}]).encode())
    expect("asset outside this repository fails", run(foreign, "9"), False, "unexpected asset URL")

    class Endless(Fake):
        def __call__(self, url: str, accept: str):
            return 200, json.dumps([{"tag_name": url, "draft": False, "prerelease": False, "assets": []}]).encode()
    expect("endless listing fails", run(Endless(), "1", allow=True), False, "more than 50 pages")

    # Inputs.
    for bad in ("0", "abc", "", "1.2", "7\n"):
        expect(f"candidate build {bad!r} is refused", run(two_releases(), bad), False, "is not a positive whole number")
    expect("foreign SUFeedURL fails", run(two_releases(), "8", feed="https://example.com/appcast.xml"), False,
           "SUFeedURL is")

    # Channel isolation: personal prereleases never block production releases, and vice versa.
    mixed = github([
        rel("v1.0.0-personal.50", appcast(("50", "50")), prerelease=True),
        rel("personal-feed", appcast(("50", "50")), prerelease=True),
        rel("v1.0.0", appcast(("5", "5")), prerelease=False),
    ])
    expect("production ignores personal prereleases", run(mixed, "6", channel="production"), True,
           "highest published build 5 (v1.0.0)")
    personal_only = github([rel("v1.0.0-personal.50", appcast(("50", "50")), prerelease=True)])
    expect("first production release succeeds even after personal prereleases exist",
           run(personal_only, "1", allow=True, tag="v1.0.0", channel="production"), True, "first release")
    personal_feed = f"https://github.com/{REPO}/releases/download/personal-feed/appcast.xml"
    expect("personal channel enforces monotonicity over personal prereleases",
           run(mixed, "50", tag="v1.0.1-personal.50", feed=personal_feed, channel="personal"), False,
           "already published")
    expect("personal channel accepts build above highest personal prerelease",
           run(mixed, "51", tag="v1.0.1-personal.51", feed=personal_feed, channel="personal"), True,
           "highest published build 50")
    prod_only = github([rel("v2.0.0", appcast(("99", "99")), prerelease=False)])
    expect("first personal prerelease succeeds even after higher production builds exist",
           run(prod_only, "1", allow=True, tag="v1.0.0-personal.1", feed=personal_feed, channel="personal"),
           True, "first release")
    expect("production channel rejects personal-feed SUFeedURL",
           run(two_releases(), "8", feed=personal_feed, channel="production"), False, "SUFeedURL is")

    static_checks()
    print(f"\n{PASS_COUNT} passed, {FAIL_COUNT} failed")
    return 1 if FAIL_COUNT else 0


def _asset_error() -> Fake:
    fake = github([rel("v1.0.0", (200, b""))])
    for url in list(fake.responses):
        if "/assets/" in url:
            fake.responses[url] = OSError("connection reset")
    return fake


if __name__ == "__main__":
    raise SystemExit(main())
