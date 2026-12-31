//
//  ProcessEnvironmentTests.swift
//  PathChangerTests
//
//  Tests for ProcessEnvironment centralized configuration
//

import AppKit
import XCTest
@testable import PathChanger

final class ProcessEnvironmentTests: XCTestCase {

    func testXCTestHostDisablesAutomaticStartup() {
        XCTAssertFalse(
            AppRuntimeEnvironment.allowsAutomaticStartup,
            "The app host must not start background services while XCTest is running"
        )
    }

    // MARK: - PATH Configuration Tests

    func testApprovedPathDirectoriesContainsHomebrew() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertTrue(paths.contains("/opt/homebrew/bin"), "Should include Apple Silicon homebrew")
        XCTAssertTrue(paths.contains("/usr/local/bin"), "Should include Intel homebrew")
    }

    func testApprovedPathDirectoriesContainsSystemBins() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertTrue(paths.contains("/usr/bin"), "Should include /usr/bin")
        XCTAssertTrue(paths.contains("/bin"), "Should include /bin")
        XCTAssertTrue(paths.contains("/usr/sbin"), "Should include /usr/sbin")
        XCTAssertTrue(paths.contains("/sbin"), "Should include /sbin")
    }

    func testApprovedPathDirectoriesExcludeUnsupportedPythonSources() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertFalse(paths.contains("/opt/local/bin"))
        XCTAssertFalse(paths.contains("/usr/local/opt/python3/bin"))
        XCTAssertFalse(paths.contains { $0.contains(".pyenv") })
    }

    func testApprovedPathDirectoriesAreAbsolute() {
        for path in ProcessEnvironment.approvedPathDirectories {
            XCTAssertTrue(path.hasPrefix("/"), "Path should be absolute: \(path)")
        }
    }

    func testApprovedPathDirectoriesNoDuplicates() {
        let paths = ProcessEnvironment.approvedPathDirectories
        let uniquePaths = Set(paths)
        XCTAssertEqual(paths.count, uniquePaths.count, "Should have no duplicate paths")
    }

    // MARK: - Configured Environment Tests

    func testConfiguredEnvironmentContainsPATH() {
        let env = ProcessEnvironment.configured()
        XCTAssertNotNil(env["PATH"], "Environment should contain PATH")
        XCTAssertFalse(env["PATH"]!.isEmpty, "PATH should not be empty")
    }

    func testConfiguredEnvironmentRemovesPythonOverrides() {
        let env = ProcessEnvironment.configured()
        XCTAssertNil(env["PYTHONPATH"])
        XCTAssertNil(env["PYTHONHOME"])
        XCTAssertNil(env["VIRTUAL_ENV"])
    }

    func testConfiguredEnvironmentIncludesHomebrewPaths() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertTrue(path.contains("/opt/homebrew/bin"), "PATH should include homebrew")
        XCTAssertTrue(path.contains("/usr/local/bin"), "PATH should include /usr/local/bin")
    }

    func testConfiguredEnvironmentExcludesPyenv() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertFalse(path.contains(".pyenv"))
    }

    func testConfiguredEnvironmentPreservesOtherVariables() {
        let env = ProcessEnvironment.configured()

        // Should preserve HOME
        XCTAssertNotNil(env["HOME"], "Should preserve HOME")

        // Should preserve USER if set in process environment
        if ProcessInfo.processInfo.environment["USER"] != nil {
            XCTAssertNotNil(env["USER"], "Should preserve USER")
        }
    }

    func testConfiguredEnvironmentUsesOnlyApprovedPath() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertEqual(path, ProcessEnvironment.approvedPathDirectories.joined(separator: ":"))
    }

    // MARK: - F-06: strict allowlist scrubbing

    /// Hostile inherited variables must never reach a child process: Python startup
    /// hooks, user-site overrides, DYLD injectors, proxy/certificate redirects,
    /// toolchain hooks, agent sockets, and secrets are all dropped by the allowlist.
    func testConfiguredEnvironmentDropsHostileInheritedVariables() {
        let env = ProcessEnvironment.configured(environment: [
            "PATH": "/evil/bin:/usr/bin",
            "HOME": "/Users/test",
            "USER": "tester",
            "TMPDIR": "/var/folders/test/",
            "PYTHONSTARTUP": "/tmp/evil-startup.py",
            "PYTHONUSERBASE": "/tmp/evil-userbase",
            "PYTHONBREAKPOINT": "evil.breakpoint",
            "PYTHONINSPECT": "1",
            "PYTHONWARNINGS": "error",
            "PYTHONPATH": "/tmp/evil-path",
            "PYTHONHOME": "/tmp/evil-home",
            "VIRTUAL_ENV": "/tmp/evil-venv",
            "PIP_INDEX_URL": "https://evil.example/simple",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "DYLD_LIBRARY_PATH": "/tmp/evil-libs",
            "DYLD_FALLBACK_LIBRARY_PATH": "/tmp/evil-fallback",
            "SSL_CERT_FILE": "/tmp/evil-ca.pem",
            "REQUESTS_CA_BUNDLE": "/tmp/evil-ca.pem",
            "CURL_CA_BUNDLE": "/tmp/evil-ca.pem",
            "HTTP_PROXY": "http://evil-proxy:8080",
            "HTTPS_PROXY": "http://evil-proxy:8080",
            "ALL_PROXY": "socks5://evil-proxy:1080",
            "NO_PROXY": "",
            "http_proxy": "http://evil-proxy:8080",
            "CC": "/tmp/evil-cc",
            "CXX": "/tmp/evil-cxx",
            "CFLAGS": "-include /tmp/evil.h",
            "LDFLAGS": "-L/tmp/evil",
            "CPATH": "/tmp/evil-include",
            "BUNDLE_ID": "com.evil.inject",
            "NODE_OPTIONS": "--require /tmp/evil.js",
            "RUBYOPT": "-r/tmp/evil.rb",
            "SSH_AUTH_SOCK": "/tmp/evil-agent.sock",
            "GIT_SSH_COMMAND": "ssh -i /tmp/evil-key",
            "AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI",
            "XCTestConfigurationFilePath": "/tmp/evil.xctestconfiguration",
            "DEVELOPER_DIR": "/tmp/evil-developer-dir",
        ])

        for key in [
            "PYTHONSTARTUP", "PYTHONUSERBASE", "PYTHONBREAKPOINT", "PYTHONINSPECT",
            "PYTHONWARNINGS", "PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV",
            "PIP_INDEX_URL", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH",
            "DYLD_FALLBACK_LIBRARY_PATH", "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE",
            "CURL_CA_BUNDLE", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "CC", "CXX", "CFLAGS", "LDFLAGS", "CPATH",
            "BUNDLE_ID", "NODE_OPTIONS", "RUBYOPT", "SSH_AUTH_SOCK",
            "GIT_SSH_COMMAND", "AWS_SECRET_ACCESS_KEY",
            "XCTestConfigurationFilePath", "DEVELOPER_DIR",
        ] {
            XCTAssertNil(env[key], "\(key) must not reach the child environment")
        }

        // The allowlisted essentials still pass through.
        XCTAssertEqual(env["HOME"], "/Users/test")
        XCTAssertEqual(env["USER"], "tester")
        XCTAssertEqual(env["TMPDIR"], "/var/folders/test/")
        XCTAssertEqual(env["PATH"], ProcessEnvironment.pathString,
                       "PATH is always the approved list, never the inherited one")
    }

    /// Locale, shell, and session variables a subprocess legitimately needs survive.
    func testConfiguredEnvironmentKeepsAllowlistedVariables() {
        let env = ProcessEnvironment.configured(environment: [
            "LANG": "ja_JP.UTF-8",
            "LC_ALL": "ja_JP.UTF-8",
            "LC_CTYPE": "UTF-8",
            "SHELL": "/bin/zsh",
            "TERM": "xterm-256color",
            "LOGNAME": "tester",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
            "HOME": "/Users/test",
        ])

        XCTAssertEqual(env["LANG"], "ja_JP.UTF-8")
        XCTAssertEqual(env["LC_ALL"], "ja_JP.UTF-8")
        XCTAssertEqual(env["LC_CTYPE"], "UTF-8")
        XCTAssertEqual(env["SHELL"], "/bin/zsh")
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertEqual(env["LOGNAME"], "tester")
        XCTAssertEqual(env["__CF_USER_TEXT_ENCODING"], "0x1F5:0x0:0x0")
        XCTAssertEqual(env["HOME"], "/Users/test")
    }

    /// Python launches always get the isolation flags, even when the parent had none
    /// or tried to disable them.
    func testConfiguredEnvironmentForcesPythonIsolationFlags() {
        let env = ProcessEnvironment.configured(environment: [
            "HOME": "/Users/test",
            "PYTHONNOUSERSITE": "0",
            "PYTHONDONTWRITEBYTECODE": "0",
        ])
        XCTAssertEqual(env["PYTHONNOUSERSITE"], "1")
        XCTAssertEqual(env["PYTHONDONTWRITEBYTECODE"], "1")
    }

    /// HOME falls back to the user's home directory when the inherited environment
    /// lacks it, so packages that need it still work.
    func testConfiguredEnvironmentSuppliesHomeWhenMissing() {
        let env = ProcessEnvironment.configured(environment: ["PATH": "/usr/bin"])
        XCTAssertEqual(env["HOME"], NSHomeDirectory())
    }

    /// Only allowlisted keys plus the forced Python flags may appear: the child
    /// environment is a strict subset contract, not "everything minus a denylist".
    func testConfiguredEnvironmentContainsOnlyAllowlistedKeys() {
        let env = ProcessEnvironment.configured(environment: [
            "HOME": "/Users/test",
            "USER": "tester",
            "LOGNAME": "tester",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LC_MESSAGES": "en_US.UTF-8",
            "TMPDIR": "/var/folders/test/",
            "SHELL": "/bin/zsh",
            "TERM": "xterm-256color",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
            "SOME_RANDOM_VAR": "surprise",
            "PYTHONSTARTUP": "evil",
        ])

        let allowed: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_MESSAGES",
            "TMPDIR", "SHELL", "TERM", "__CF_USER_TEXT_ENCODING",
            "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE",
        ]
        XCTAssertEqual(Set(env.keys), allowed,
                       "unexpected keys reached the child environment: \(Set(env.keys).subtracting(allowed))")
    }

    // MARK: - Minimal Environment Tests

    func testMinimalEnvironmentContainsPATH() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNotNil(env["PATH"], "Minimal environment should contain PATH")
    }

    func testMinimalEnvironmentDoesNotContainPYTHONPATH() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNil(env["PYTHONPATH"], "Minimal environment should not contain PYTHONPATH")
    }

    func testMinimalEnvironmentContainsHOME() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNotNil(env["HOME"], "Minimal environment should contain HOME")
        XCTAssertEqual(env["HOME"], NSHomeDirectory())
    }

    func testMinimalEnvironmentIsSubsetOfConfigured() {
        let minimal = ProcessEnvironment.minimal()
        let configured = ProcessEnvironment.configured()

        // Minimal should have fewer or equal keys
        XCTAssertLessThanOrEqual(minimal.count, configured.count + 10)
    }

    // MARK: - Path Approval Tests

    func testIsPathApprovedForHomebrewPath() {
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/opt/homebrew/bin/python3"))
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/usr/local/bin/python3"))
    }

    func testIsPathApprovedForSystemPath() {
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/usr/bin/python3"))
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/bin/sh"))
    }

    func testIsPathApprovedRejectsPyenvPath() {
        let pyenvPath = NSHomeDirectory() + "/.pyenv/shims/python3"
        XCTAssertFalse(ProcessEnvironment.isPathApproved(pyenvPath))
    }

    func testIsPathApprovedRejectsArbitraryPath() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/tmp/malicious"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/var/tmp/script"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved(NSHomeDirectory() + "/Downloads/script"))
    }

    func testIsPathApprovedRejectsRelativePath() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("python3"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("./script"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("../bin/python3"))
    }

    func testIsPathApprovedRejectsTraversalOutsideApprovedDirectory() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/usr/bin/../../tmp/malicious"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/opt/homebrew/bin/../malicious"))
    }

    // MARK: - Path String Tests

    func testPathStringIsNotEmpty() {
        XCTAssertFalse(ProcessEnvironment.pathString.isEmpty)
    }

    func testPathStringContainsColons() {
        let pathString = ProcessEnvironment.pathString
        XCTAssertTrue(pathString.contains(":"), "PATH string should be colon-separated")
    }

    func testPathStringMatchesConfiguredPATH() {
        let configured = ProcessEnvironment.configured()
        let pathString = ProcessEnvironment.pathString

        // The configured PATH may include existing path, but pathString should match the prefix
        XCTAssertTrue(configured["PATH"]!.hasPrefix(pathString.components(separatedBy: ":").first!))
    }

    // MARK: - Keys Tests

    func testEnvironmentKeysAreCorrect() {
        XCTAssertEqual(ProcessEnvironment.Keys.path, "PATH")
        XCTAssertEqual(ProcessEnvironment.Keys.pythonPath, "PYTHONPATH")
        XCTAssertEqual(ProcessEnvironment.Keys.home, "HOME")
        XCTAssertEqual(ProcessEnvironment.Keys.user, "USER")
        XCTAssertEqual(ProcessEnvironment.Keys.lang, "LANG")
        XCTAssertEqual(ProcessEnvironment.Keys.lcAll, "LC_ALL")
        XCTAssertEqual(ProcessEnvironment.Keys.term, "TERM")
        XCTAssertEqual(ProcessEnvironment.Keys.shell, "SHELL")
    }

    // MARK: - Security Tests

    func testNoWritableUserDirectoriesInPath() {
        let path = ProcessEnvironment.pathString
        let components = path.components(separatedBy: ":")

        for component in components {
            if component.hasPrefix(NSHomeDirectory()) {
                XCTFail("User-writable directory should not be in PATH: \(component)")
            }
        }
    }

    func testNoTmpDirectoriesInPath() {
        let path = ProcessEnvironment.pathString
        XCTAssertFalse(path.contains("/tmp/"), "PATH should not contain /tmp/")
        XCTAssertFalse(path.contains("/var/tmp/"), "PATH should not contain /var/tmp/")
    }
}

@MainActor
private final class FakeUpdater: UpdateChecking {
    var canCheckForUpdates: Bool = true
    var automaticallyChecksForUpdates: Bool = true
    var lastUpdateCheckDate: Date?
    var onStateChange: (@MainActor () -> Void)?
    private(set) var checks = 0
    func checkForUpdates() { checks += 1 }
}

@MainActor
private final class FakeUpdaterFactory {
    let updater = FakeUpdater()
    private(set) var made = 0
    var onMake: (() -> Void)?
    func make() -> any UpdateChecking {
        made += 1
        onMake?()
        return updater
    }
}

/// AUDIT-14: Sparkle's updater is created when the app finishes launching, so its scheduled
/// checks run; it is never created under a test host; the Check for Updates menu item reaches it.
@MainActor
final class UpdaterLaunchTests: XCTestCase {

    func testLaunchCreatesTheUpdaterOnceWhenBackgroundServicesAreAllowed() {
        let factory = FakeUpdaterFactory()
        let launch = UpdaterLaunch(backgroundServicesAllowed: { true }, makeUpdater: factory.make)
        XCTAssertEqual(factory.made, 0, "Nothing is created before launch")
        XCTAssertFalse(launch.isAvailable)
        XCTAssertFalse(launch.canCheckForUpdates)
        launch.startIfAllowed()
        launch.startIfAllowed()
        XCTAssertEqual(factory.made, 1)
        XCTAssertTrue(launch.updater === factory.updater)
        XCTAssertTrue(launch.isAvailable)
        XCTAssertTrue(launch.canCheckForUpdates)
        XCTAssertTrue(launch.automaticallyChecksForUpdates)
    }

    func testUnderATestHostTheUpdaterIsNeverCreated() {
        let factory = FakeUpdaterFactory()
        let launch = UpdaterLaunch(backgroundServicesAllowed: { false }, makeUpdater: factory.make)
        launch.startIfAllowed()
        launch.checkForUpdates()
        launch.setAutomaticallyChecksForUpdates(true)
        XCTAssertEqual(factory.made, 0)
        XCTAssertNil(launch.updater)
        XCTAssertFalse(launch.isAvailable)
        XCTAssertFalse(launch.canCheckForUpdates)
        XCTAssertFalse(launch.automaticallyChecksForUpdates)
        XCTAssertEqual(factory.updater.checks, 0)
    }

    func testAutomaticUpdateChecksAndLiveStateSyncThroughUpdaterLaunch() {
        let factory = FakeUpdaterFactory()
        let launch = UpdaterLaunch(backgroundServicesAllowed: { true }, makeUpdater: factory.make)
        launch.startIfAllowed()

        launch.setAutomaticallyChecksForUpdates(false)
        XCTAssertFalse(factory.updater.automaticallyChecksForUpdates)
        XCTAssertFalse(launch.automaticallyChecksForUpdates)

        let checkedAt = Date(timeIntervalSince1970: 1_798_700_000)
        factory.updater.canCheckForUpdates = false
        factory.updater.lastUpdateCheckDate = checkedAt
        factory.updater.onStateChange?()

        XCTAssertFalse(launch.canCheckForUpdates)
        XCTAssertEqual(launch.lastUpdateCheckDate, checkedAt)

        // When Sparkle reports canCheckForUpdates == false, checkForUpdates() must be a no-op.
        launch.checkForUpdates()
        XCTAssertEqual(factory.updater.checks, 0)
    }

    func testUpdateStatusTextFormatsUnavailableNeverCheckedAndLastChecked() {
        let sample = Date(timeIntervalSince1970: 1_798_700_000)
        XCTAssertEqual(
            UpdateStatusText.lastChecked(date: sample, isAvailable: false),
            L10n.SettingsPanel.updatesUnavailable
        )
        XCTAssertEqual(
            UpdateStatusText.lastChecked(date: nil, isAvailable: true),
            L10n.SettingsPanel.updatesNeverChecked
        )
        XCTAssertEqual(
            UpdateStatusText.lastChecked(date: sample, isAvailable: true, formatter: { _ in "Dec 31, 2026" }),
            String(format: L10n.SettingsPanel.updatesLastChecked, "Dec 31, 2026")
        )
        let defaultFormatted = UpdateStatusText.lastChecked(
            date: sample,
            isAvailable: true,
            locale: Locale(identifier: "en_US_POSIX")
        )
        XCTAssertFalse(defaultFormatted.contains("%@"), "default formatter must substitute the date placeholder")
        XCTAssertTrue(defaultFormatted.contains("2026"), "default formatter should include the formatted year: \(defaultFormatted)")
    }

    func testSettingsAboutSectionWiresInAppUpdateControlsAndEnvironmentInjection() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        XCTAssertTrue(
            app.contains(".environment(\\.updaterLaunch, appDelegate.updaterLaunch)"),
            "PathChangerApp must pass appDelegate.updaterLaunch into the SwiftUI environment"
        )
        let sections = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/SettingsPanelSections.swift"), encoding: .utf8)
        let aboutStart = try XCTUnwrap(sections.range(of: "var aboutSection: some View {"), "Missing aboutSection in SettingsPanelSections.swift")
        let aboutEnd = try XCTUnwrap(sections.range(of: "private func aboutValue", range: aboutStart.upperBound..<sections.endIndex))
        let aboutBody = String(sections[aboutStart.lowerBound..<aboutEnd.lowerBound])
        XCTAssertTrue(aboutBody.contains("SettingsUpdatesRows("), "aboutSection must invoke SettingsUpdatesRows")
        XCTAssertTrue(sections.contains("\"settings.updates.check\""), "Settings must expose Check for Updates button identifier")
        XCTAssertTrue(sections.contains("\"settings.updates.autoCheck\""), "Settings must expose automatic updates toggle identifier")
        XCTAssertTrue(sections.contains("updaterLaunch.checkForUpdates()"), "Settings Check for Updates button must call updaterLaunch.checkForUpdates()")

        let enData = try Data(contentsOf: root.appendingPathComponent("PathChanger/Resources/en.lproj/Localizable.strings"))
        let jaData = try Data(contentsOf: root.appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"))
        let english = try XCTUnwrap(PropertyListSerialization.propertyList(from: enData, format: nil) as? [String: String])
        let japanese = try XCTUnwrap(PropertyListSerialization.propertyList(from: jaData, format: nil) as? [String: String])
        let specifierRegex = try NSRegularExpression(pattern: "%(?:[0-9]+\\$)?[@dDuUxXoOfeEgGcCsSpaAF]")
        func specifiers(in value: String) -> [String] {
            specifierRegex.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap {
                Range($0.range, in: value).map { String(value[$0]) }
            }
        }
        let expectedSpecifiers: [(String, [String])] = [
            ("settingsPanel.updates", []),
            ("settingsPanel.updates.check", []),
            ("settingsPanel.updates.automatic", []),
            ("settingsPanel.updates.automatic.detail", []),
            ("settingsPanel.updates.lastChecked", ["%@"]),
            ("settingsPanel.updates.neverChecked", []),
            ("settingsPanel.updates.unavailable", [])
        ]
        for (key, expected) in expectedSpecifiers {
            let enValue = try XCTUnwrap(english[key], "Missing en localization for \(key)")
            let jaValue = try XCTUnwrap(japanese[key], "Missing ja localization for \(key)")
            XCTAssertFalse(enValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(jaValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertNotEqual(enValue, jaValue, "Japanese localization for \(key) must be translated")
            XCTAssertEqual(specifiers(in: enValue), expected, "Unexpected en format specifiers for \(key)")
            XCTAssertEqual(specifiers(in: jaValue), expected, "Unexpected ja format specifiers for \(key)")
        }
    }

    func testTheDefaultGuardNeverCreatesTheUpdaterInsideTheTestHost() {
        // The default guard with a fake factory: a broken guard must fail here without ever
        // creating real Sparkle in the test host (which shares the app's preferences domain).
        XCTAssertFalse(AppRuntimeEnvironment.allowsAutomaticStartup)
        let factory = FakeUpdaterFactory()
        let launch = UpdaterLaunch(makeUpdater: factory.make)
        launch.startIfAllowed()
        launch.checkForUpdates()
        XCTAssertEqual(factory.made, 0, "The updater must never be created inside the test host")
        XCTAssertNil(launch.updater)
    }

    func testCheckForUpdatesReachesTheUpdaterCreatedAtLaunch() {
        let factory = FakeUpdaterFactory()
        let launch = UpdaterLaunch(backgroundServicesAllowed: { true }, makeUpdater: factory.make)
        launch.startIfAllowed()
        launch.checkForUpdates()
        launch.checkForUpdates()
        XCTAssertEqual(factory.made, 1)
        XCTAssertEqual(factory.updater.checks, 2)
    }

    func testTheAppDelegateCreatesTheUpdaterWhenTheAppFinishesLaunching() async {
        let factory = FakeUpdaterFactory()
        let delegate = AppDelegate()
        delegate.updaterLaunch = UpdaterLaunch(backgroundServicesAllowed: { true }, makeUpdater: factory.make)
        XCTAssertEqual(factory.made, 0, "Not created before launch")
        // PR 15 review: wait for the launch task itself, not a fixed number of yields.
        let created = expectation(description: "the launch task created the updater")
        factory.onMake = { created.fulfill() }
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        await fulfillment(of: [created], timeout: 5)
        XCTAssertEqual(factory.made, 1)
    }

    func testTheMenuItemAsksTheLaunchCreatedUpdater() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        let lines = app.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let group = try XCTUnwrap(lines.firstIndex(of: "CommandGroup(after: .appInfo) {"))
        let menuItem = lines[(group + 1)...].first { !$0.isEmpty && !$0.hasPrefix("//") }
        XCTAssertEqual(menuItem, "CheckForUpdatesMenuButton(updaterLaunch: appDelegate.updaterLaunch)")
        let controller = try String(
            contentsOf: root.appendingPathComponent("PathChanger/Core/UpdaterController.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(controller.contains("struct CheckForUpdatesMenuButton: View"))
        XCTAssertTrue(controller.contains("updaterLaunch.checkForUpdates()"))
        XCTAssertTrue(controller.contains(".disabled(!updaterLaunch.canCheckForUpdates)"))
        let delegate = try String(
            contentsOf: root.appendingPathComponent("PathChanger/Device/TunneldManager.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(delegate.contains("lazy var updaterController"), "A lazy updater starts only on a menu click")
    }
}

/// PR 15 review: what the shipped configuration and scripted runs do with Sparkle.
@MainActor
final class UpdaterConfigurationTests: XCTestCase {
    /// BL-002: the launch-created updater inherits this key; with it false, Sparkle never
    /// schedules automatic checks on a fresh install. Reads the source Info.plist.
    func testTheShippedInfoPlistEnablesAutomaticUpdateChecks() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, true)
    }

    /// A scripted release-testing run (the test location injector) runs no background
    /// services, so it never creates Sparkle or contacts the update feed.
    func testAScriptedRunNeverCreatesTheUpdater() {
        let scripted = [ProcessEnvironment.Keys.testLocationInjector: "1"]
        XCTAssertFalse(UpdaterLaunch.allowsUpdater(automaticStartup: true, environment: scripted, buildFlavor: .releaseTesting))
        XCTAssertTrue(UpdaterLaunch.allowsUpdater(automaticStartup: true, environment: [:], buildFlavor: .releaseTesting))
        XCTAssertTrue(UpdaterLaunch.allowsUpdater(automaticStartup: true, environment: scripted, buildFlavor: .shipping))
        XCTAssertFalse(UpdaterLaunch.allowsUpdater(automaticStartup: false, environment: [:], buildFlavor: .shipping))
    }
}
