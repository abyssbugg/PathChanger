#!/usr/bin/env python3
"""Validate parity between SwiftPM configuration and the Xcode wrapper.

Production remediation F-22 (lane l-release): this validator previously checked
only that PathChanger.xcodeproj/project.pbxproj *exists*. It now parses the
generated project's XCBuildConfiguration blocks and asserts that the settings
and sources XcodeGen actually emitted match the contract declared in
project.yml / Package.swift / Resources/Info.plist — i.e. the wrapper cannot
silently drift from the authored spec (a stale pbxproj, a dropped
ENABLE_HARDENED_RUNTIME, an entitlements file leaking back into Resources, or a
Sparkle pin mismatch all fail here).
"""

from __future__ import annotations

import plistlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT_SPEC = ROOT / "project.yml"
PROJECT_FILE = ROOT / "PathChanger.xcodeproj" / "project.pbxproj"
PACKAGE_FILE = ROOT / "Package.swift"
SHIPPED_PLIST = ROOT / "Resources" / "Info.plist"
# There used to be a second, unused Info.plist at PathChanger/Info.plist that was excluded
# from both build definitions. It has been removed; this path is retained only so the check
# below can assert it does not come back.
REMOVED_DUPLICATE_PLIST = ROOT / "PathChanger" / "Info.plist"
ENTITLEMENTS = ROOT / "Resources" / "PathChanger.entitlements"
APP_ENTRY = ROOT / "PathChanger" / "PathChangerApp.swift"
TEST_ROOT = ROOT / "Tests" / "PathChangerTests"
LOCALIZATION_ROOT = ROOT / "PathChanger" / "Resources"
APP_ICON = ROOT / "Resources" / "AppIcon.icns"

APP_BUNDLE_ID = "com.pathchanger.app"
TEST_BUNDLE_ID = "com.pathchanger.app.tests"
EXPECTED_CONFIGS = ("Debug", "Release", "ReleaseTesting")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def require_text(path: Path, snippets: list[str]) -> str:
    require(path.is_file(), f"Missing required file: {path.relative_to(ROOT)}")
    text = path.read_text(encoding="utf-8")
    for snippet in snippets:
        require(snippet in text, f"{path.relative_to(ROOT)} missing: {snippet}")
    return text


def require_nonempty_string(plist_data: dict[str, object], key: str) -> str:
    value = plist_data.get(key)
    require(isinstance(value, str) and bool(value.strip()), f"{key} must be a non-empty string")
    return value


def validate_required_paths() -> None:
    required_files = [
        PACKAGE_FILE,
        SHIPPED_PLIST,
        ENTITLEMENTS,
        APP_ENTRY,
        LOCALIZATION_ROOT / "en.lproj" / "Localizable.strings",
        LOCALIZATION_ROOT / "ja.lproj" / "Localizable.strings",
        APP_ICON,
    ]
    for path in required_files:
        require(path.is_file(), f"Missing required file: {path.relative_to(ROOT)}")
    require(TEST_ROOT.is_dir(), f"Missing required directory: {TEST_ROOT.relative_to(ROOT)}")
    require(
        not REMOVED_DUPLICATE_PLIST.exists(),
        "PathChanger/Info.plist must not be reintroduced: Resources/Info.plist is the only "
        "shipped plist, and a second one silently diverges",
    )


def validate_package() -> None:
    package = require_text(
        PACKAGE_FILE,
        [
            '.macOS(.v14)',
            '.executable(name: "PathChanger", targets: ["PathChanger"])',
            'https://github.com/sparkle-project/Sparkle',
            '.product(name: "Sparkle", package: "Sparkle")',
            'path: "Tests/PathChangerTests"',
        ],
    )
    require(
        'exclude: ["Info.plist"]' not in package,
        "Package.swift should no longer exclude PathChanger/Info.plist: that file has been removed",
    )


def validate_app_entry() -> None:
    entry_text = APP_ENTRY.read_text(encoding="utf-8")
    entry_count = len(re.findall(r"(?m)^\s*@main\s*$", entry_text))
    require(entry_count == 1, f"Expected one @main annotation in PathChangerApp.swift, found {entry_count}")


def validate_shipped_plist() -> None:
    with SHIPPED_PLIST.open("rb") as handle:
        shipped = plistlib.load(handle)
    require(shipped.get("CFBundleIdentifier") == APP_BUNDLE_ID, "Unexpected shipped bundle identifier")
    require_nonempty_string(shipped, "CFBundleShortVersionString")
    require_nonempty_string(shipped, "CFBundleVersion")
    require_nonempty_string(shipped, "SUFeedURL")
    require_nonempty_string(shipped, "SUPublicEDKey")
    # F-21: the app contains no NSAppleScript/AppleEvents usage (PrivilegedTunnelCommand's
    # production allowlist is empty), so NSAppleEventsUsageDescription was deliberately
    # removed from the shipped plist. If a live AppleEvents path ever returns, restore the
    # key AND the com.apple.security.automation.apple-events entitlement together.
    require(
        "NSAppleEventsUsageDescription" not in shipped,
        "NSAppleEventsUsageDescription must stay absent while no AppleEvents code path exists (F-21)",
    )


def validate_project_spec() -> None:
    spec = require_text(
        PROJECT_SPEC,
        [
            "name: PathChanger",
            'macOS: "14.0"',
            "PRODUCT_BUNDLE_IDENTIFIER: com.pathchanger.app",
            "INFOPLIST_FILE: Resources/Info.plist",
            "CODE_SIGN_ENTITLEMENTS: Resources/PathChanger.entitlements",
            "path: PathChanger/Resources",
            "path: Resources/AppIcon.icns",
            "package: Sparkle",
            "hostApplication: PathChanger",
            "PathChangerTests:",
            # F-21: shipping (Release) builds must carry the Hardened Runtime flag.
            "ENABLE_HARDENED_RUNTIME: YES",
        ],
    )
    require("INFOPLIST_FILE: PathChanger/Info.plist" not in spec, "Wrapper must not select the excluded plist")
    require("PathChanger/PathChangerApp.swift" not in spec, "Wrapper must include the source tree, not duplicate the entry file")
    # F-21: entitlements belong in the signature, never in Contents/Resources.
    require(
        "path: Resources/PathChanger.entitlements" not in spec,
        "project.yml must not list PathChanger.entitlements as a resources buildPhase source",
    )


# ---------------------------------------------------------------------------
# Generated-project parity (F-22): parse project.pbxproj instead of only
# asserting the file exists.
# ---------------------------------------------------------------------------

_PBX_CONFIG_RE = re.compile(
    r"(?P<uuid>[0-9A-F]{24}) /\* (?P<name>[^*]+) \*/ = \{\s*"
    r"isa = XCBuildConfiguration;\s*"
    r"buildSettings = \{(?P<settings>.*?)\n\t\t\t\};\s*"
    r"name = (?P<configname>[^;]+);",
    re.DOTALL,
)
# Scalar build settings only. Multi-line array values (parenthesised lists)
# never match because they contain no ';' on the key line.
_PBX_SETTING_RE = re.compile(r"^\s*([A-Z][A-Z0-9_]*)\s*=\s*(\"[^\"]*\"|[^;{}\n]+);", re.MULTILINE)


def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value.startswith('"') and value.endswith('"'):
        return value[1:-1]
    return value


def parse_pbxproj_configs(pbxproj_text: str) -> dict[str, dict[str, str]]:
    """Return {config_name: {SETTING: value}} for every XCBuildConfiguration.

    Configurations that share a name (app target, test target and project-level
    all have Debug/Release/ReleaseTesting) are merged by name; callers that
    need per-target granularity classify on PRODUCT_BUNDLE_IDENTIFIER inside
    the settings instead.
    """
    configs: dict[str, dict[str, str]] = {}
    bundle_by_name: dict[str, str] = {}
    for match in _PBX_CONFIG_RE.finditer(pbxproj_text):
        name = match.group("configname").strip()
        settings = {
            key: _unquote(value)
            for key, value in _PBX_SETTING_RE.findall(match.group("settings"))
        }
        bundle_id = settings.get("PRODUCT_BUNDLE_IDENTIFIER", "")
        bucket = bundle_id or "__project__"
        key = f"{name}::{bucket}"
        configs.setdefault(key, settings)
        bundle_by_name[key] = bucket
    return configs


def _app_configs(configs: dict[str, dict[str, str]]) -> dict[str, dict[str, str]]:
    return {
        key.split("::", 1)[0]: settings
        for key, settings in configs.items()
        if key.endswith(f"::{APP_BUNDLE_ID}")
    }


def _test_configs(configs: dict[str, dict[str, str]]) -> dict[str, dict[str, str]]:
    return {
        key.split("::", 1)[0]: settings
        for key, settings in configs.items()
        if key.endswith(f"::{TEST_BUNDLE_ID}")
    }


def validate_generated_project() -> None:
    require(PROJECT_FILE.is_file(), "Generated PathChanger.xcodeproj/project.pbxproj is missing")
    text = PROJECT_FILE.read_text(encoding="utf-8")

    # Entitlements must never appear as a bundled resource again (F-21): every
    # remaining mention has to be the CODE_SIGN_ENTITLEMENTS build setting.
    for line in text.splitlines():
        if "PathChanger.entitlements" in line:
            require(
                "CODE_SIGN_ENTITLEMENTS" in line,
                "PathChanger.entitlements referenced outside CODE_SIGN_ENTITLEMENTS "
                f"(entitlements belong in the signature, not the bundle): {line.strip()}",
            )
    require(
        "PathChanger.entitlements in Resources" not in text,
        "PathChanger.entitlements must not be a member of the Resources build phase",
    )

    # Sparkle package pin parity: pbxproj must pin the same exactVersion that
    # project.yml and Package.swift declare.
    spec = PROJECT_SPEC.read_text(encoding="utf-8")
    pin_match = re.search(r"exactVersion:\s*([0-9]+\.[0-9]+\.[0-9]+)", spec)
    require(pin_match, "project.yml has no Sparkle exactVersion pin")
    sparkle_version = pin_match.group(1)
    require(
        f'version = {sparkle_version};' in text and "kind = exactVersion;" in text,
        f"project.pbxproj does not pin Sparkle exactVersion {sparkle_version}",
    )
    require(
        'repositoryURL = "https://github.com/sparkle-project/Sparkle";' in text,
        "project.pbxproj does not reference the Sparkle package repository",
    )
    require(
        "productName = Sparkle;" in text,
        "project.pbxproj has no XCSwiftPackageProductDependency for Sparkle",
    )

    # Target/source parity.
    require(
        "PathChangerApp.swift in Sources" in text,
        "project.pbxproj Sources phase is missing PathChangerApp.swift",
    )
    require(
        "location_bridge.py in Resources" in text,
        "project.pbxproj Resources phase is missing scripts/location_bridge.py",
    )
    require(
        "AppIcon.icns in Resources" in text,
        "project.pbxproj Resources phase is missing Resources/AppIcon.icns",
    )
    require(
        'productType = "com.apple.product-type.application";' in text,
        "project.pbxproj PathChanger target is not an application product",
    )
    require(
        'productType = "com.apple.product-type.bundle.unit-test";' in text,
        "project.pbxproj PathChangerTests target is not a unit-test bundle",
    )

    configs = parse_pbxproj_configs(text)

    app = _app_configs(configs)
    tests = _test_configs(configs)
    require(
        set(app) == set(EXPECTED_CONFIGS),
        f"PathChanger app target configs in pbxproj are {sorted(app)}, expected {list(EXPECTED_CONFIGS)}",
    )
    require(
        set(tests) == set(EXPECTED_CONFIGS),
        f"PathChangerTests target configs in pbxproj are {sorted(tests)}, expected {list(EXPECTED_CONFIGS)}",
    )

    for name, settings in app.items():
        require(
            settings.get("PRODUCT_BUNDLE_IDENTIFIER") == APP_BUNDLE_ID,
            f"PathChanger {name} PRODUCT_BUNDLE_IDENTIFIER is {settings.get('PRODUCT_BUNDLE_IDENTIFIER')}",
        )
        require(
            settings.get("INFOPLIST_FILE") == "Resources/Info.plist",
            f"PathChanger {name} INFOPLIST_FILE is {settings.get('INFOPLIST_FILE')}",
        )
        require(
            settings.get("CODE_SIGN_ENTITLEMENTS") == "Resources/PathChanger.entitlements",
            f"PathChanger {name} CODE_SIGN_ENTITLEMENTS is {settings.get('CODE_SIGN_ENTITLEMENTS')}",
        )
        require(
            settings.get("GENERATE_INFOPLIST_FILE") == "NO",
            f"PathChanger {name} must keep GENERATE_INFOPLIST_FILE = NO (shipped plist is authored)",
        )
        require(
            settings.get("MACOSX_DEPLOYMENT_TARGET", "").startswith("14"),
            f"PathChanger {name} MACOSX_DEPLOYMENT_TARGET is {settings.get('MACOSX_DEPLOYMENT_TARGET')}",
        )

    # Per-config contract mirrored from project.yml.
    require(
        app["Release"].get("ENABLE_HARDENED_RUNTIME") == "YES",
        "PathChanger Release config lacks ENABLE_HARDENED_RUNTIME = YES (F-21)",
    )
    require(
        app["Release"].get("ENABLE_TESTABILITY") == "NO",
        "PathChanger Release config must keep ENABLE_TESTABILITY = NO",
    )
    require(
        app["Debug"].get("ENABLE_TESTABILITY") == "YES",
        "PathChanger Debug config must keep ENABLE_TESTABILITY = YES",
    )
    require(
        app["ReleaseTesting"].get("ENABLE_TESTABILITY") == "YES",
        "PathChanger ReleaseTesting config must keep ENABLE_TESTABILITY = YES",
    )
    require(
        "DEBUG" in app["ReleaseTesting"].get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", ""),
        "PathChanger ReleaseTesting config must keep SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG",
    )

    for name, settings in tests.items():
        require(
            settings.get("PRODUCT_BUNDLE_IDENTIFIER") == TEST_BUNDLE_ID,
            f"PathChangerTests {name} PRODUCT_BUNDLE_IDENTIFIER is {settings.get('PRODUCT_BUNDLE_IDENTIFIER')}",
        )
        require(
            settings.get("GENERATE_INFOPLIST_FILE") == "YES",
            f"PathChangerTests {name} must keep GENERATE_INFOPLIST_FILE = YES",
        )
        require(
            "PathChanger.app" in settings.get("TEST_HOST", ""),
            f"PathChangerTests {name} TEST_HOST does not point at the PathChanger app",
        )


def main() -> int:
    """Return 0 on success and 1 on validation failure."""
    try:
        require(ROOT.is_dir(), f"Repository root is not a directory: {ROOT}")
        validate_required_paths()
        validate_package()
        validate_app_entry()
        validate_shipped_plist()
        validate_project_spec()
        validate_generated_project()
        print("Xcode wrapper parity checks passed")
        return 0
    except AssertionError as error:
        print(f"Xcode wrapper parity check failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
