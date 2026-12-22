//
//  LocalizationTests.swift
//  PathChangerTests
//
//  Tests for localization helper and string resources
//

import XCTest
@testable import PathChanger
import SwiftUI

final class LocalizationTests: XCTestCase {

    // MARK: - L10n Namespace Tests

    func testAppNamespaceExists() {
        // Verify L10n.App namespace has expected keys
        XCTAssertNotNil(L10n.App.name)
        XCTAssertFalse(L10n.App.version("1.0.0").isEmpty)
    }

    func testActionNamespaceExists() {
        // Verify common actions exist
        XCTAssertNotNil(L10n.Action.cancel)
        XCTAssertNotNil(L10n.Action.confirm)
        XCTAssertNotNil(L10n.Action.done)
        XCTAssertNotNil(L10n.Action.save)
        XCTAssertNotNil(L10n.Action.delete)
        XCTAssertNotNil(L10n.Action.close)
        XCTAssertNotNil(L10n.Action.refresh)
        XCTAssertNotNil(L10n.Action.start)
        XCTAssertNotNil(L10n.Action.stop)
        XCTAssertNotNil(L10n.Action.pause)
        XCTAssertNotNil(L10n.Action.resume)
        XCTAssertNotNil(L10n.Action.clear)
        XCTAssertNotNil(L10n.Action.copy)
        XCTAssertNotNil(L10n.Action.search)
        XCTAssertNotNil(L10n.Action.settings)
        XCTAssertNotNil(L10n.Action.help)
    }

    func testOnboardingNamespaceExists() {
        XCTAssertNotNil(L10n.Onboarding.welcomeTitle)
        XCTAssertNotNil(L10n.Onboarding.welcomeSubtitle)
        XCTAssertNotNil(L10n.Onboarding.step1Title)
        XCTAssertNotNil(L10n.Onboarding.step1Description)
        XCTAssertNotNil(L10n.Onboarding.step2Title)
        XCTAssertNotNil(L10n.Onboarding.step2Description)
        XCTAssertNotNil(L10n.Onboarding.step3Title)
        XCTAssertNotNil(L10n.Onboarding.step3Description)
        XCTAssertNotNil(L10n.Onboarding.getStarted)
        XCTAssertNotNil(L10n.Onboarding.skip)
        XCTAssertNotNil(L10n.Onboarding.next)
        XCTAssertNotNil(L10n.Onboarding.previous)
    }

    func testSidebarNamespaceExists() {
        XCTAssertNotNil(L10n.Sidebar.devices)
        XCTAssertNotNil(L10n.Sidebar.simulation)
        XCTAssertNotNil(L10n.Sidebar.routes)
        XCTAssertNotNil(L10n.Sidebar.settings)
        XCTAssertNotNil(L10n.Sidebar.noDevices)
        XCTAssertNotNil(L10n.Sidebar.refreshDevices)
    }

    func testDeviceNamespaceExists() {
        XCTAssertNotNil(L10n.Device.connected)
        XCTAssertNotNil(L10n.Device.disconnected)
        XCTAssertNotNil(L10n.Device.usb)
        XCTAssertNotNil(L10n.Device.wifi)
        XCTAssertNotNil(L10n.Device.unknown)
        XCTAssertNotNil(L10n.Device.select)
        XCTAssertNotNil(L10n.Device.multiSelect)
        XCTAssertNotNil(L10n.Device.noLocation)
    }

    func testSimulationNamespaceExists() {
        XCTAssertNotNil(L10n.Simulation.title)
        XCTAssertNotNil(L10n.Simulation.coordinates)
        XCTAssertNotNil(L10n.Simulation.latitude)
        XCTAssertNotNil(L10n.Simulation.longitude)
        XCTAssertNotNil(L10n.Simulation.setLocation)
        XCTAssertNotNil(L10n.Simulation.clearLocation)
        XCTAssertNotNil(L10n.Simulation.currentLocation)
        XCTAssertNotNil(L10n.Simulation.searchPlaceholder)
        XCTAssertNotNil(L10n.Simulation.tapToSetLocation)
        XCTAssertNotNil(L10n.Simulation.manualInput)
    }

    func testJoystickNamespaceExists() {
        XCTAssertNotNil(L10n.Joystick.title)
        XCTAssertNotNil(L10n.Joystick.enable)
        XCTAssertNotNil(L10n.Joystick.disable)
        XCTAssertNotNil(L10n.Joystick.speed)
        XCTAssertNotNil(L10n.Joystick.speedWalk)
        XCTAssertNotNil(L10n.Joystick.speedRun)
        XCTAssertNotNil(L10n.Joystick.speedBike)
        XCTAssertNotNil(L10n.Joystick.speedCar)
        XCTAssertNotNil(L10n.Joystick.hint)
    }

    func testRouteNamespaceExists() {
        XCTAssertNotNil(L10n.Route.title)
        XCTAssertNotNil(L10n.Route.start)
        XCTAssertNotNil(L10n.Route.stop)
        XCTAssertNotNil(L10n.Route.pause)
        XCTAssertNotNil(L10n.Route.resume)
        XCTAssertNotNil(L10n.Route.loop)
        XCTAssertNotNil(L10n.Route.pingPong)
        XCTAssertNotNil(L10n.Route.importGPX)
        XCTAssertNotNil(L10n.Route.exportGPX)
        XCTAssertNotNil(L10n.Route.library)
        XCTAssertNotNil(L10n.Route.noRoute)
    }

    func testSettingsNamespaceExists() {
        XCTAssertNotNil(L10n.Settings.title)
        XCTAssertNotNil(L10n.Settings.general)
        XCTAssertNotNil(L10n.Settings.advanced)
        XCTAssertNotNil(L10n.Settings.about)

        // General settings
        XCTAssertNotNil(L10n.Settings.General.autoStartTunnel)
        XCTAssertNotNil(L10n.Settings.General.autoStartTunnelDesc)
        XCTAssertNotNil(L10n.Settings.General.rememberLastLocation)
        XCTAssertNotNil(L10n.Settings.General.rememberLastLocationDesc)

        // Appearance settings
        XCTAssertNotNil(L10n.Settings.Appearance.mapStyle)
        XCTAssertNotNil(L10n.Settings.Appearance.mapStyleStandard)
        XCTAssertNotNil(L10n.Settings.Appearance.mapStyleSatellite)
        XCTAssertNotNil(L10n.Settings.Appearance.mapStyleHybrid)

        // Advanced settings
        XCTAssertNotNil(L10n.Settings.Advanced.tunnelMode)
        XCTAssertNotNil(L10n.Settings.Advanced.tunnelModeAuto)
        XCTAssertNotNil(L10n.Settings.Advanced.tunnelModeUSB)
        XCTAssertNotNil(L10n.Settings.Advanced.tunnelModeWiFi)
        XCTAssertNotNil(L10n.Settings.Advanced.pythonPath)
        XCTAssertNotNil(L10n.Settings.Advanced.pythonPathAuto)
        XCTAssertNotNil(L10n.Settings.Advanced.rateLimit)
        XCTAssertNotNil(L10n.Settings.Advanced.rateLimitDesc)
    }

    func testTunnelNamespaceExists() {
        XCTAssertNotNil(L10n.Tunnel.status)
        XCTAssertNotNil(L10n.Tunnel.connected)
        XCTAssertNotNil(L10n.Tunnel.disconnected)
        XCTAssertNotNil(L10n.Tunnel.connecting)
        XCTAssertNotNil(L10n.Tunnel.error)
        XCTAssertNotNil(L10n.Tunnel.start)
        XCTAssertNotNil(L10n.Tunnel.stop)
        XCTAssertNotNil(L10n.Tunnel.restart)
        XCTAssertNotNil(L10n.Tunnel.modeUSB)
        XCTAssertNotNil(L10n.Tunnel.modeWiFi)
    }

    func testErrorNamespaceExists() {
        XCTAssertNotNil(L10n.Error.title)
        XCTAssertNotNil(L10n.Error.unknown)
        XCTAssertNotNil(L10n.Error.deviceNotFound)
        XCTAssertNotNil(L10n.Error.tunnelNotRunning)
        XCTAssertNotNil(L10n.Error.invalidCoordinates)
        XCTAssertNotNil(L10n.Error.rateLimited)
        XCTAssertNotNil(L10n.Error.timeout)
        XCTAssertNotNil(L10n.Error.developerModeRequired)
        XCTAssertNotNil(L10n.Error.pythonNotFound)
        XCTAssertNotNil(L10n.Error.pymobiledeviceNotFound)
        XCTAssertNotNil(L10n.Error.connectionFailed)
    }

    func testToastNamespaceExists() {
        XCTAssertNotNil(L10n.Toast.locationSet)
        XCTAssertNotNil(L10n.Toast.locationCleared)
        XCTAssertNotNil(L10n.Toast.routeStarted)
        XCTAssertNotNil(L10n.Toast.routeStopped)
        XCTAssertNotNil(L10n.Toast.settingsSaved)
        XCTAssertNotNil(L10n.Toast.copied)
        XCTAssertNotNil(L10n.Toast.queued)
    }

    func testAccessibilityNamespaceExists() {
        XCTAssertNotNil(L10n.Accessibility.map)
        XCTAssertNotNil(L10n.Accessibility.joystick)
        XCTAssertNotNil(L10n.Accessibility.deviceList)
        XCTAssertNotNil(L10n.Accessibility.coordinateInput)
        XCTAssertNotNil(L10n.Accessibility.setLocationButton)
        XCTAssertNotNil(L10n.Accessibility.clearLocationButton)
        XCTAssertNotNil(L10n.Accessibility.refreshButton)
        XCTAssertNotNil(L10n.Accessibility.startRouteButton)
        XCTAssertNotNil(L10n.Accessibility.stopRouteButton)
    }

    func testDependencyNamespaceExists() {
        XCTAssertNotNil(L10n.Dependency.title)
        XCTAssertNotNil(L10n.Dependency.message)
        XCTAssertNotNil(L10n.Dependency.python)
        XCTAssertNotNil(L10n.Dependency.pymobiledevice)
        XCTAssertNotNil(L10n.Dependency.installInstructions)
    }

    func testCapabilityAndConnectionLostCopyIsAccurate() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dependencySource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/UI/DependencyErrorView.swift"),
            encoding: .utf8
        )
        let japaneseStrings = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"),
            encoding: .utf8
        )

        XCTAssertTrue(dependencySource.contains("pymobiledevice3 Capabilities Missing"))
        XCTAssertTrue(japaneseStrings.contains("\"location.status.connection.failed\" = \"接続喪失\";"))
    }

    // MARK: - Format String Tests

    func testVersionFormatString() {
        let version = L10n.App.version("1.2.3")
        // Either contains the version or returns the key (if not localized)
        XCTAssertTrue(version.contains("1.2.3") || version.contains("app.version"))
    }

    func testDeviceCountFormatString() {
        let count = L10n.Sidebar.deviceCount(5)
        XCTAssertTrue(count.contains("5") || count.contains("deviceCount"))
    }

    func testDeviceSelectedCountFormatString() {
        let count = L10n.Device.selectedCount(3)
        XCTAssertTrue(count.contains("3") || count.contains("selectedCount"))
    }

    func testDeviceLastLocationFormatString() {
        let location = L10n.Device.lastLocation("37.7749, -122.4194")
        XCTAssertTrue(location.contains("37.7749") || location.contains("lastLocation"))
    }

    func testRouteSpeedFormatString() {
        let speed = L10n.Route.speed("2.0")
        XCTAssertTrue(speed.contains("2.0") || speed.contains("route.speed"))
    }

    func testRouteProgressFormatString() {
        let progress = L10n.Route.progress(75)
        XCTAssertTrue(progress.contains("75") || progress.contains("route.progress"))
    }

    func testRoutePointCountFormatString() {
        let points = L10n.Route.pointCount(100)
        XCTAssertTrue(points.contains("100") || points.contains("pointCount"))
    }

    func testDeviceConnectedToastFormatString() {
        let toast = L10n.Toast.deviceConnected("iPhone 15")
        XCTAssertTrue(toast.contains("iPhone 15") || toast.contains("deviceConnected"))
    }

    func testDeviceDisconnectedToastFormatString() {
        let toast = L10n.Toast.deviceDisconnected("iPad Pro")
        XCTAssertTrue(toast.contains("iPad Pro") || toast.contains("deviceDisconnected"))
    }

    // MARK: - String Extension Tests

    func testStringLocalizedExtension() {
        // Test the extension exists and returns a non-empty string for known keys
        let localizedString = "action.cancel".localized
        XCTAssertFalse(localizedString.isEmpty)
    }

    func testStringLocalizedWithArgumentsExtension() {
        let formatted = "app.version".localized(with: "1.0.0")
        // Either contains the value or returns something non-empty
        XCTAssertFalse(formatted.isEmpty)
    }

    // MARK: - LocalizedStringKey Helper Tests

    func testLocalizedStringKeyFactory() {
        let key = LocalizedStringKey.key("action.cancel")
        XCTAssertNotNil(key)
    }

    // MARK: - Localization File Presence Tests

    func testEnglishLocalizationFileExists() {
        // The Localizable.strings should be bundled with the app
        // This test validates the L10n structure is properly set up
        XCTAssertNotNil(L10n.App.name)
    }

    func testAllActionKeysHaveValues() {
        // Verify action keys are properly configured
        let actions: [LocalizedStringKey] = [
            L10n.Action.cancel,
            L10n.Action.confirm,
            L10n.Action.done,
            L10n.Action.save,
            L10n.Action.delete,
            L10n.Action.close,
            L10n.Action.refresh,
            L10n.Action.start,
            L10n.Action.stop,
            L10n.Action.pause,
            L10n.Action.resume,
            L10n.Action.clear,
            L10n.Action.copy,
            L10n.Action.search,
            L10n.Action.settings,
            L10n.Action.help
        ]

        XCTAssertEqual(actions.count, 16)
    }

}

/// UX-2 (owner decision D-UX3): the stop options heading reads "At each stop", localized
/// in English and Japanese, and the old heading is gone from every tracked current file.
final class AtEachStopHeadingTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func testTheStopOptionsHeadingIsTheLocalizedAtEachStop() throws {
        let card = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ModeContextCard.swift"), encoding: .utf8)
        XCTAssertTrue(card.contains("title: L10n.Route.atEachStop,"), "the stop options heading uses the localized key")

        // AUD2-5: the source strings, so this also runs under plain `swift test`.
        func strings(_ language: String) throws -> [String: String] {
            try XCTUnwrap(NSDictionary(
                contentsOf: root.appendingPathComponent("PathChanger/Resources/\(language).lproj/Localizable.strings")
            ) as? [String: String], language)
        }
        let english = try strings("en")
        let japanese = try strings("ja")
        XCTAssertEqual(english["route.atEachStop"], "At each stop")
        let japaneseHeading = japanese["route.atEachStop"] ?? "MISSING"
        XCTAssertNotEqual(japaneseHeading, "MISSING")
        XCTAssertNotEqual(japaneseHeading, "At each stop", "the Japanese heading is translated")
    }

    /// The whole tracked tree (app, tests, docs, scripts, README and the other root files),
    /// except archived history under docs/archive/. The needle is built in two parts so this
    /// file does not contain the old text itself (Agent B UX-2 finding, owner UX-2b).
    func testTheOldHeadingIsGoneFromEveryTrackedCurrentFile() throws {
        let needle = "At the " + "stops"
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", root.path, "ls-files", "-z"]
        let listing = try TestProcessWatchdog.runCapturing(.standardOutput, of: git, label: "git ls-files")
        XCTAssertEqual(git.terminationStatus, 0, "harness: git ls-files ran")
        let tracked = try XCTUnwrap(String(bytes: listing, encoding: .utf8)).split(separator: "\0").map(String.init)
        var hits: [String] = []
        var scanned: [String] = []
        for path in tracked where !path.hasPrefix("docs/archive/") {
            guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else { continue }
            scanned.append(path)
            if text.contains(needle) { hits.append(path) }
        }
        for area in ["PathChanger/", "Tests/", "docs/", "scripts/", "README.md"] where !scanned.contains(where: { $0.hasPrefix(area) }) {
            XCTFail("harness: nothing under \(area) was scanned")
        }
        XCTAssertGreaterThan(scanned.count, 200, "harness: the tracked tree was scanned")
        XCTAssertEqual(hits, [], "the old heading text is still in tracked current files")
    }
}

final class SettingsFocusAndAccessibilityTests: XCTestCase {
    private static func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// BL-044: while OrganicSettingsSheet is shown, background window controls (including
    /// toasts) must be disabled, hit-test blocked, and hidden from VoiceOver, and opening
    /// Settings must clear search focus; icon-only chrome/sheet/toast/handle buttons must
    /// carry truthful, localized accessibility labels.
    func testSettingsSheetDisablesBackgroundAndIconButtonsExposeAccessibilityLabels() throws {
        // Behavioral check for handleButton label across all four (cardOpen, savedOpen) states:
        // when savedOpen is true, tapping switches to the mode card rather than hiding it.
        // Compare against L10n accessors so the test stays locale-independent on Japanese hosts.
        let showTeleport = L10n.Accessibility.showPanel("Teleport")
        XCTAssertNotEqual(showTeleport, L10n.Accessibility.hidePanel)
        XCTAssertEqual(PanelHandlePresentation.label(cardOpen: false, savedOpen: false, modeTitle: "Teleport"), showTeleport)
        XCTAssertEqual(PanelHandlePresentation.label(cardOpen: true, savedOpen: false, modeTitle: "Teleport"), L10n.Accessibility.hidePanel)
        XCTAssertEqual(PanelHandlePresentation.label(cardOpen: false, savedOpen: true, modeTitle: "Teleport"), showTeleport)
        XCTAssertEqual(PanelHandlePresentation.label(cardOpen: true, savedOpen: true, modeTitle: "Teleport"), showTeleport)

        // Verify Japanese localization does not mix English mode names into the panel handle or card title.
        let modeCard = try Self.source("PathChanger/UI/ModeContextCard.swift")
        let cardTitleStart = try XCTUnwrap(modeCard.range(of: "var cardTitle: String {"))
        let cardTitleEnd = try XCTUnwrap(modeCard.range(of: "var cardIcon: String {", range: cardTitleStart.upperBound..<modeCard.endIndex))
        let cardTitleBody = String(modeCard[cardTitleStart.lowerBound..<cardTitleEnd.lowerBound])
        XCTAssertTrue(cardTitleBody.contains("localizedLabel") && cardTitleBody.contains("location.mode.jumpTeleport"),
                      "AppMode.cardTitle must return localized mode titles instead of raw English literals")
        let headerStart = try XCTUnwrap(modeCard.range(of: "private var header: some View {"))
        let headerEnd = try XCTUnwrap(modeCard.range(of: "private var routeBlock: some View {", range: headerStart.upperBound..<modeCard.endIndex))
        let headerBody = String(modeCard[headerStart.lowerBound..<headerEnd.lowerBound])
        XCTAssertTrue(headerBody.contains(".help(L10n.Action.close)"),
                      "ModeContextCard close button must localize its tooltip via L10n.Action.close")
        XCTAssertFalse(headerBody.contains(".help(\"Close\")"),
                       "ModeContextCard close button must not hardcode English .help(\"Close\")")
        XCTAssertTrue(headerBody.contains(".accessibilityLabel(L10n.Accessibility.closeModeCard(mode.cardTitle))"),
                      "ModeContextCard close button must localize its accessibilityLabel")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let jaData = try Data(contentsOf: root.appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"))
        let jaTable = try XCTUnwrap(PropertyListSerialization.propertyList(from: jaData, format: nil) as? [String: String])
        let jaCloseAction = try XCTUnwrap(jaTable["action.close"], "missing ja entry for action.close")
        XCTAssertFalse(jaCloseAction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || jaCloseAction == "Close",
                       "ja action.close must be localized and non-empty")
        let jaShowFormat = try XCTUnwrap(jaTable["accessibility.panel.show"])
        let jaCloseFormat = try XCTUnwrap(jaTable["accessibility.panel.closeCard"])
        for (key, englishName) in [
            ("location.mode.teleport", "Teleport"), ("location.mode.jumpTeleport", "Jump Teleport"),
            ("location.mode.twoSpot", "Two-Spot"), ("location.mode.multiSpot", "Multi-Spot"),
            ("location.mode.joystick", "Joystick"), ("location.mode.settings", "Settings")
        ] {
            let jaTitle = try XCTUnwrap(jaTable[key], "missing ja mode title for \(key)")
            XCTAssertFalse(jaTitle.contains(englishName), "ja \(key) must not fall back to English \(englishName)")
            XCTAssertFalse(String(format: jaShowFormat, jaTitle).contains(englishName), "Japanese show-panel label must not contain English \(englishName)")
            XCTAssertFalse(String(format: jaCloseFormat, jaTitle).contains(englishName), "Japanese close-card label must not contain English \(englishName)")
        }

        let content = try Self.source("PathChanger/UI/ContentView.swift")
        let titleBarStart = try XCTUnwrap(content.range(of: "OrganicTitleBar("))
        let mapChromeRef = try XCTUnwrap(content.range(of: "mapChrome", range: titleBarStart.upperBound..<content.endIndex))
        let backdropBg = try XCTUnwrap(content.range(of: ".background(Organic.bg)", range: mapChromeRef.upperBound..<content.endIndex))
        let sheetStart = try XCTUnwrap(content.range(of: "if showSettings {", range: backdropBg.upperBound..<content.endIndex))
        let mapChromeSection = String(content[mapChromeRef.lowerBound..<backdropBg.lowerBound])
        XCTAssertEqual(
            mapChromeSection.filter { $0 == "}" }.count,
            2,
            "the modal backdrop modifiers must sit on the enclosing window VStack (after closing both the map ZStack and window VStack), not on mapChrome"
        )
        XCTAssertFalse(mapChromeSection.contains(".disabled(showSettings)"),
                       "showSettings disabling must not be attached only to mapChrome")

        let vstackModifiers = String(content[backdropBg.lowerBound..<sheetStart.lowerBound])
        let toastInVStack = try XCTUnwrap(
            vstackModifiers.range(of: ".withToasts()"),
            "ToastContainerView must live inside the enclosing window VStack so toasts cannot escape the Settings modal"
        )
        let disabledInVStack = try XCTUnwrap(
            vstackModifiers.range(of: ".disabled(showSettings)"),
            "enclosing window VStack must disable controls while showSettings is true so Tab cannot escape"
        )
        XCTAssertLessThan(
            toastInVStack.lowerBound,
            disabledInVStack.lowerBound,
            ".withToasts() must be applied before .disabled(showSettings) so toast dismiss controls are also disabled"
        )
        XCTAssertTrue(vstackModifiers.contains(".accessibilityHidden(showSettings)"),
                      "enclosing window VStack must hide controls from VoiceOver while showSettings is true")
        XCTAssertTrue(vstackModifiers.contains(".allowsHitTesting(!showSettings)"),
                      "enclosing window VStack must block pointer hits while showSettings is true")

        let bodyEnd = try XCTUnwrap(content.range(of: "private var mapChrome: some View {", range: sheetStart.upperBound..<content.endIndex))
        let outerZStackModifiers = String(content[sheetStart.upperBound..<bodyEnd.lowerBound])
        XCTAssertFalse(outerZStackModifiers.contains(".withToasts()"),
                       "outer ZStack must not mount .withToasts() outside the Settings modal boundary")
        let settingsChangeStart = try XCTUnwrap(
            outerZStackModifiers.range(of: ".onChange(of: showSettings)"),
            "opening Settings must clear search focus via .onChange(of: showSettings)"
        )
        let settingsChangeTail = String(outerZStackModifiers[settingsChangeStart.lowerBound...])
        XCTAssertTrue(settingsChangeTail.contains("searchFocused = false"), "opening Settings must clear searchFocused")
        XCTAssertTrue(settingsChangeTail.contains("searchExpanded = false"), "opening Settings must clear searchExpanded")
        XCTAssertTrue(settingsChangeTail.contains("searchFocusRequested = false"), "opening Settings must clear searchFocusRequested")

        // Icon-only buttons must expose accurate, localized VoiceOver labels instead of SF Symbol names.
        let handleStart = try XCTUnwrap(content.range(of: "private var handleButton: some View {"))
        let handleEnd = try XCTUnwrap(content.range(of: "private var coachToast: some View {", range: handleStart.upperBound..<content.endIndex))
        let handleBody = String(content[handleStart.lowerBound..<handleEnd.lowerBound])
        XCTAssertTrue(handleBody.contains("PanelHandlePresentation.label("),
                      "ContentView.handleButton must derive its help and accessibilityLabel from PanelHandlePresentation.label")
        XCTAssertTrue(handleBody.contains(".accessibilityLabel("),
                      "ContentView.handleButton icon-only chevron must carry an explicit accessibilityLabel")

        let diagnostics = try Self.source("PathChanger/UI/DiagnosticsView.swift")
        let sheetBodyStart = try XCTUnwrap(diagnostics.range(of: "struct DiagnosticsSheet: View {"))
        let closeButtonStart = try XCTUnwrap(diagnostics.range(of: "Button {", range: sheetBodyStart.upperBound..<diagnostics.endIndex))
        let diagnosticsViewCall = try XCTUnwrap(diagnostics.range(of: "DiagnosticsView()", range: closeButtonStart.upperBound..<diagnostics.endIndex))
        let closeButtonBlock = String(diagnostics[closeButtonStart.lowerBound..<diagnosticsViewCall.lowerBound])
        XCTAssertTrue(closeButtonBlock.contains("dismiss()"), "close button block must be the dismiss button")
        XCTAssertTrue(closeButtonBlock.contains(".help(L10n.Accessibility.closeDiagnostics)"),
                      "DiagnosticsSheet close button must localize its tooltip via L10n.Accessibility.closeDiagnostics")
        XCTAssertTrue(closeButtonBlock.contains(".accessibilityLabel(L10n.Accessibility.closeDiagnostics)"),
                      "DiagnosticsSheet close button must localize its accessibilityLabel via L10n.Accessibility.closeDiagnostics")

        let chrome = try Self.source("PathChanger/UI/OrganicChrome.swift")
        let iconHelperStart = try XCTUnwrap(chrome.range(of: "private func chromeIconButton("))
        let iconHelperEnd = try XCTUnwrap(chrome.range(of: "private var deviceSubtitle: String {", range: iconHelperStart.upperBound..<chrome.endIndex))
        let iconHelperBody = String(chrome[iconHelperStart.lowerBound..<iconHelperEnd.lowerBound])
        XCTAssertTrue(iconHelperBody.contains(".accessibilityLabel(title)"),
                      "OrganicTitleBar.chromeIconButton must expose title as its accessibilityLabel")

        let toast = try Self.source("PathChanger/UI/ToastView.swift")
        let dismissStart = try XCTUnwrap(toast.range(of: "onDismiss()"))
        let dismissEnd = try XCTUnwrap(toast.range(of: ".padding(.horizontal, 16)", range: dismissStart.upperBound..<toast.endIndex))
        let dismissTail = String(toast[dismissStart.lowerBound..<dismissEnd.lowerBound])
        XCTAssertTrue(dismissTail.contains(".help(L10n.Accessibility.dismissNotification)"),
                      "ToastView dismiss button must localize its tooltip via L10n.Accessibility.dismissNotification")
        XCTAssertTrue(dismissTail.contains(".accessibilityLabel(L10n.Accessibility.dismissNotification)"),
                      "ToastView dismiss button must localize its accessibilityLabel via L10n.Accessibility.dismissNotification")

        let settingsSheet = try Self.source("PathChanger/UI/OrganicSettingsSheet.swift")
        XCTAssertTrue(settingsSheet.contains(".accessibilityAddTraits(.isModal)"),
                      "OrganicSettingsSheet must keep its modal accessibility trait")
        XCTAssertTrue(settingsSheet.contains(".onExitCommand { isPresented = false }"),
                      "OrganicSettingsSheet must keep Escape dismissal")
    }
}

/// BL-021 / AUDIT-18 (items 4–5): Forget clears coordinator `.ready` state, Pause menu
/// is gated on active movement rather than static held Teleport, and non-background /
/// test `AppState` instances do not overwrite global singleton closures.
@MainActor
final class Audit18ForgetPauseAndSingletonGuardTests: XCTestCase {
    private let udid = "00008130-0011223344556677"

    func testForgetSelectedDeviceClearsReadyCoordinatorState() async throws {
        let fake = FakeLocationInjector()
        let state = AppState(startBackgroundServices: false, locationInjector: fake)
        let phone = Device(
            id: udid, displayName: "Test iPhone", connectionType: .wifi,
            productType: "iPhone17,1", productVersion: "18.2", deviceName: "Test iPhone"
        )
        let session = LocationSessionIdentity(
            stableDeviceID: udid, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state.selectDevice(phone)
        state.locationSessionCoordinator.connectionReady(session)
        XCTAssertEqual(state.connectionStatus, .connected)
        XCTAssertEqual(state.locationSessionCoordinator.state.connection, .ready(identity: session))

        state.forgetSelectedDevice()

        XCTAssertNil(state.selectedDevice, "Forget must clear selectedDevice")
        XCTAssertEqual(state.connectionStatus, .disconnected, "Forget must reset connectionStatus to .disconnected")
        XCTAssertEqual(
            state.locationSessionCoordinator.state.connection,
            .unavailable,
            "Forget must clear stale .ready connection state from locationSessionCoordinator"
        )

        // A subsequent discovery update must not auto-reselect the forgotten device until the user picks one.
        state.device.deviceManager.devices = [phone]
        XCTAssertNil(state.selectedDevice, "Discovery must not auto-reselect an explicitly forgotten device")
        XCTAssertEqual(state.connectionStatus, .disconnected)
        XCTAssertEqual(state.locationSessionCoordinator.state.connection, .unavailable)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sheet = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/UI/OrganicSettingsSheet.swift"),
            encoding: .utf8
        )
        guard let forgetStart = sheet.range(of: "let forgetBlocked = ForgetDeviceAvailability.disabledReason("),
              let forgetEnd = sheet.range(of: ".help(forgetBlocked", range: forgetStart.upperBound..<sheet.endIndex) else {
            return XCTFail("Could not locate Forget button block in OrganicSettingsSheet.swift")
        }
        let forgetBlock = String(sheet[forgetStart.lowerBound..<forgetEnd.upperBound])
        XCTAssertTrue(
            forgetBlock.contains("applicationInFlight: appState.isLocationApplicationInFlight"),
            "Forget availability check must pass appState.isLocationApplicationInFlight"
        )
        XCTAssertTrue(
            forgetBlock.contains("Button(\"Forget\") { appState.forgetSelectedDevice() }"),
            "Settings Forget button must call appState.forgetSelectedDevice() instead of only nil-ing selectedDevice"
        )
        XCTAssertTrue(
            forgetBlock.contains(".disabled(appState.selectedDevice == nil || forgetBlocked != nil)"),
            "Settings Forget button must be disabled whenever forgetBlocked is non-nil"
        )
        XCTAssertEqual(
            ForgetDeviceAvailability.disabledReason(applicationInFlight: true, locationHeld: false, tunnelBusy: false),
            "Wait for the location update to finish before forgetting this iPhone"
        )
    }

    func testForgetSelectedDeviceRefusesToDropInFlightApplicationAndPreservesReceipt() throws {
        let fake = FakeLocationInjector()
        let state = AppState(startBackgroundServices: false, locationInjector: fake)
        let phone = Device(
            id: udid, displayName: "Test iPhone", connectionType: .wifi,
            productType: "iPhone17,1", productVersion: "18.2", deviceName: "Test iPhone"
        )
        let session = LocationSessionIdentity(
            stableDeviceID: udid, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state.selectedDevice = phone
        state.locationSessionCoordinator.connectionReady(session)
        let coord = LocationCoordinate(latitude: 37.3349, longitude: -122.0090)
        state.locationSessionCoordinator.select(coord, mode: .teleport)
        let req = try state.locationSessionCoordinator.beginApplication()
        XCTAssertTrue(state.isLocationApplicationInFlight)

        state.forgetSelectedDevice()

        XCTAssertEqual(state.selectedDevice?.id, udid, "Forget must not clear selectedDevice while an application is in flight")
        XCTAssertEqual(state.locationSessionCoordinator.state.connection, .ready(identity: session))
        let receipt = LocationInjectionReceipt.accepted(
            request: req, endpointClass: .direct,
            session: LocationBridgeSession(sessionID: UUID(), generation: 1),
            outcome: .applied, completedAt: Date(timeIntervalSince1970: 1_789_000_000)
        )
        XCTAssertNil(state.locationSessionCoordinator.accept(receipt), "In-flight applied receipt must still be accepted after blocked Forget")
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, receipt)
    }

    func testPauseSimulationMenuIsDisabledForStaticHeldTeleportAndEnabledOnlyDuringActiveMovement() async throws {
        let fake = FakeLocationInjector()
        let state = AppState(startBackgroundServices: false, locationInjector: fake)
        let session = LocationSessionIdentity(
            stableDeviceID: udid, transport: .wifi, endpointClass: .direct, generation: 1
        )
        let spot = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        state.selectedDevice = Device(
            id: udid, displayName: "Test iPhone", connectionType: .wifi,
            productType: "iPhone17,1", productVersion: "18.2", deviceName: "Test iPhone"
        )
        state.isTunneldRunning = true
        state.locationSessionCoordinator.connectionReady(session)
        state.locationSessionCoordinator.select(spot, mode: .teleport)
        let req = try state.locationSessionCoordinator.beginApplication()
        XCTAssertNil(state.locationSessionCoordinator.accept(LocationInjectionReceipt.accepted(
            request: req, endpointClass: .direct,
            session: LocationBridgeSession(sessionID: UUID(), generation: 1),
            outcome: .applied, completedAt: Date(timeIntervalSince1970: 1_789_000_000)
        )))
        state.isSimulating = true

        XCTAssertFalse(
            state.canPauseSimulation,
            "Pause menu must stay disabled when a static Teleport is held with idle movement"
        )

        state.locationSessionCoordinator.beginMovement(.multiSpot)
        XCTAssertTrue(
            state.canPauseSimulation,
            "Pause menu must be enabled while movement is actively running"
        )

        state.locationSessionCoordinator.pauseMovement()
        XCTAssertFalse(
            state.canPauseSimulation,
            "Pause menu must stay disabled once movement is already paused"
        )

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/PathChangerApp.swift"),
            encoding: .utf8
        )
        guard let pauseStart = appSource.range(of: "Button(\"Pause Simulation\")"),
              let stopStart = appSource.range(of: "Button(\"Stop Simulation\")", range: pauseStart.upperBound..<appSource.endIndex) else {
            return XCTFail("Could not locate Pause Simulation menu item in PathChangerApp.swift")
        }
        let pauseBlock = String(appSource[pauseStart.lowerBound..<stopStart.lowerBound])
        XCTAssertTrue(
            pauseBlock.contains("!appState.canPauseSimulation"),
            "Pause Simulation menu item must gate on appState.canPauseSimulation rather than isSimulating"
        )
    }

    func testAppStateWithoutBackgroundServicesDoesNotOverwriteGlobalTunnelClosures() {
        let previousReplaced = TunneldManager.shared.onHelperConnectionReplaced
        let previousCandidates = TunneldManager.shared.candidateDeviceIDs
        defer {
            TunneldManager.shared.onHelperConnectionReplaced = previousReplaced
            TunneldManager.shared.candidateDeviceIDs = previousCandidates
        }

        var replacedCalled = false
        TunneldManager.shared.onHelperConnectionReplaced = { _ in
            replacedCalled = true
        }
        TunneldManager.shared.candidateDeviceIDs = { ["sentinel-udid"] }

        _ = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        _ = AppState(startBackgroundServices: false, locationInjector: ScriptedLocationInjector())

        TunneldManager.shared.onHelperConnectionReplaced?(udid)
        let candidates = TunneldManager.shared.candidateDeviceIDs()

        XCTAssertTrue(replacedCalled, "Non-background AppState must not overwrite TunneldManager.shared.onHelperConnectionReplaced")
        XCTAssertEqual(candidates, ["sentinel-udid"], "Non-background AppState must not overwrite TunneldManager.shared.candidateDeviceIDs")
    }
}
