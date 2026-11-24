//
//  LaneUIWiringTests.swift
//  PathChangerTests
//
//  Lane L-ui (F-15/F-26): mounted-UI wiring assertions and pure decision tests.
//  Source-string checks follow the established UIComponentTests pattern; behavior
//  that can be tested headlessly is tested as values, not strings.
//

import XCTest
@testable import PathChanger

// MARK: - Tunnel pill stays reachable while the tunnel is live (F-15.2)

final class TunnelPillEnablementTests: XCTestCase {
    /// Forgetting the selected device used to disable the pill's Stop while the tunnel
    /// was still live: isEnabled never looked at the running state.
    func testThePillStaysEnabledWhileTheTunnelRunsWithoutASelectedDevice() {
        XCTAssertTrue(TunnelPillAction.isEnabled(
            hasSelectedDevice: false, isWaitingForDevice: false,
            isAutoReconnecting: false, isRunning: true),
            "a live tunnel must always offer Stop, even with no device selected")
    }

    func testThePillEnablementRules() {
        // Unchanged rules: a selected device, a device wait, or an automatic reconnect
        // each keep the pill clickable on their own.
        XCTAssertTrue(TunnelPillAction.isEnabled(
            hasSelectedDevice: true, isWaitingForDevice: false,
            isAutoReconnecting: false, isRunning: false))
        XCTAssertTrue(TunnelPillAction.isEnabled(
            hasSelectedDevice: false, isWaitingForDevice: true,
            isAutoReconnecting: false, isRunning: false))
        XCTAssertTrue(TunnelPillAction.isEnabled(
            hasSelectedDevice: false, isWaitingForDevice: false,
            isAutoReconnecting: true, isRunning: false))
        XCTAssertFalse(TunnelPillAction.isEnabled(
            hasSelectedDevice: false, isWaitingForDevice: false,
            isAutoReconnecting: false, isRunning: false))
    }

    /// The title bar and the pill model must feed the running state into enablement —
    /// both live call sites, checked as source so a regression is caught.
    func testLiveCallSitesPassTheRunningState() throws {
        let chrome = try Self.source("OrganicChrome.swift")
        XCTAssertTrue(chrome.contains("isRunning: tunneldManager.isRunning"),
                      "the title bar's enablement must include the running tunnel")
        let content = try Self.source("ContentView.swift")
        XCTAssertTrue(content.contains("isRunning: isRunning"),
                      "TunnelPillModel.resolve must pass isRunning into isEnabled")
    }

    private static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("PathChanger/UI/\(name)"), encoding: .utf8)
    }
}

// MARK: - Forget is guarded while the tunnel or a held location owns the device (F-15.2)

final class ForgetDeviceAvailabilityTests: XCTestCase {
    func testForgetIsAllowedWithNoTunnelAndNoHeldLocation() {
        XCTAssertNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: false, tunnelStarting: false, waitingForDevice: false,
            autoReconnecting: false, locationHeld: false))
    }

    func testForgetIsBlockedWhileTheTunnelIsLive() {
        XCTAssertNotNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: true, tunnelStarting: false, waitingForDevice: false,
            autoReconnecting: false, locationHeld: false))
    }

    func testForgetIsBlockedWhileTheTunnelIsStartingOrWaiting() {
        XCTAssertNotNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: false, tunnelStarting: true, waitingForDevice: false,
            autoReconnecting: false, locationHeld: false))
        XCTAssertNotNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: false, tunnelStarting: false, waitingForDevice: true,
            autoReconnecting: false, locationHeld: false))
    }

    func testForgetIsBlockedWhileAnAutomaticReconnectIsPending() {
        XCTAssertNotNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: false, tunnelStarting: false, waitingForDevice: false,
            autoReconnecting: true, locationHeld: false))
    }

    func testForgetIsBlockedWhileALocationIsHeld() {
        XCTAssertNotNil(ForgetDeviceAvailability.disabledReason(
            tunnelRunning: false, tunnelStarting: false, waitingForDevice: false,
            autoReconnecting: false, locationHeld: true))
    }

    /// The mounted Settings sheet must consult the guard — not just clear the selection.
    func testTheSettingsSheetWiresTheGuard() throws {
        let sheet = try Self.source("OrganicSettingsSheet.swift")
        XCTAssertTrue(sheet.contains("ForgetDeviceAvailability.disabledReason"),
                      "Forget must ask ForgetDeviceAvailability before clearing the device")
        XCTAssertTrue(sheet.contains("tunneldManager.isRunning"),
                      "the guard reads the live tunnel state")
    }

    private static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("PathChanger/UI/\(name)"), encoding: .utf8)
    }
}

// MARK: - Reachable GPX import control (F-15.1)

final class GPXImportWiringTests: XCTestCase {
    /// The fileImporter lived in SimulationView but nothing mounted set the flag: the
    /// only trigger was dead InspectorPanel code. A live control must set it.
    func testALiveControlSetsShowRouteImport() throws {
        let card = try Self.source("ModeContextCard.swift")
        XCTAssertTrue(card.contains("showRouteImport = true"),
                      "a mounted view must open the GPX importer")
        XCTAssertTrue(card.contains("Import GPX"), "the control is labelled for the user")
        let simulation = try Self.source("SimulationView.swift")
        XCTAssertTrue(simulation.contains(".fileImporter"), "the importer stays mounted")
        XCTAssertTrue(simulation.contains("appState.showRouteImport"),
                      "the importer is bound to AppState.showRouteImport")
        XCTAssertTrue(simulation.contains("appState.importRoute(from: url)"),
                      "the picked file reaches the route importer")
    }

    /// The flag the button sets must be a real published binding on AppState.
    @MainActor
    func testShowRouteImportIsSettableOnAppState() {
        let state = AppState(startBackgroundServices: false)
        state.showRouteImport = true
        XCTAssertTrue(state.showRouteImport)
    }

    private static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("PathChanger/UI/\(name)"), encoding: .utf8)
    }
}

// MARK: - Units preference reaches the distance readout (F-15.3)

final class DistanceUnitsTests: XCTestCase {
    func testMetricDistanceKeepsMetersAndKilometers() {
        XCTAssertEqual(DistanceUnits.formatted(meters: 0, metric: true), "0 m")
        XCTAssertEqual(DistanceUnits.formatted(meters: 999.6, metric: true), "999 m")
        XCTAssertEqual(DistanceUnits.formatted(meters: 1000, metric: true), "1.00 km")
        XCTAssertEqual(DistanceUnits.formatted(meters: 4210, metric: true), "4.21 km")
    }

    func testImperialDistanceUsesFeetThenMiles() {
        XCTAssertEqual(DistanceUnits.formatted(meters: 100, metric: false), "328 ft")
        XCTAssertEqual(DistanceUnits.formatted(meters: 304, metric: false), "997 ft")
        XCTAssertEqual(DistanceUnits.formatted(meters: 1609.344, metric: false), "1.00 mi")
        XCTAssertEqual(DistanceUnits.formatted(meters: 5000, metric: false), "3.11 mi")
    }

    /// The card's distance metric must honor the same "unitsMetric" key the Settings
    /// segmented control writes.
    func testTheCardReadsTheUnitsPreference() throws {
        let card = try Self.source("ModeContextCard.swift")
        XCTAssertTrue(card.contains("unitsMetric"), "the card observes the Units preference")
        XCTAssertTrue(card.contains("DistanceUnits.formatted"),
                      "the distance readout formats through the shared units helper")
        let sheet = try Self.source("OrganicSettingsSheet.swift")
        XCTAssertTrue(sheet.contains("unitsMetric"), "the Settings control still writes it")
    }

    private static func source(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("PathChanger/UI/\(name)"), encoding: .utf8)
    }
}

// MARK: - Unwired settings leave the UI (F-15.3) and links tell the truth (F-15.5)

final class MountedUIHonestyTests: XCTestCase {
    private static func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private static func fileExists(_ relativePath: String) -> Bool {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    /// Settings with no consumer must not pretend to work: the auto-refresh toggle and
    /// interval picker controlled nothing (DeviceManager's refresh is fixed at 120 s),
    /// and "Tunnel Start Timeout" wrote a setting nothing reads.
    func testTheSettingsWindowDropsControlsThatControlledNothing() throws {
        let settings = try Self.source("PathChanger/UI/SettingsView.swift")
        XCTAssertFalse(settings.contains("autoRefreshDevices"),
                       "the auto-refresh toggle had no consumer")
        XCTAssertFalse(settings.contains("refreshInterval"),
                       "the refresh-interval picker had no consumer")
        XCTAssertFalse(settings.contains("tunnelTimeout"),
                       "the tunnel-start-timeout picker had no consumer")
        XCTAssertTrue(settings.contains("commandTimeout"),
                      "the wired command timeout stays")
    }

    /// "Reconnect automatically" toggled a preference nothing read: auto-reconnect is
    /// unconditional product behavior, so the dead toggle leaves the sheet.
    func testTheSettingsSheetDropsTheDeadAutoReconnectToggle() throws {
        let sheet = try Self.source("PathChanger/UI/OrganicSettingsSheet.swift")
        XCTAssertFalse(sheet.contains("autoReconnectDevice"),
                       "the toggle had no consumer")
        XCTAssertFalse(sheet.contains("Reconnect automatically"),
                       "the dead toggle's label is gone")
    }

    /// The Settings window's shortcut list must only name shortcuts that exist.
    func testTheSettingsWindowListsOnlyRealShortcuts() throws {
        let settings = try Self.source("PathChanger/UI/SettingsView.swift")
        XCTAssertFalse(settings.contains("Toggle sidebar"),
                       "there is no sidebar and no ⌘⇧S shortcut")
        XCTAssertFalse(settings.contains("Increase simulation speed"),
                       "no ⌘⌥↑/↓ speed shortcuts exist")
        XCTAssertTrue(settings.contains("⌘L"), "real shortcuts stay listed")
    }

    /// Help links point at the real repository, not a stale org or a wiki that never
    /// existed; the obsolete iOS 17.6 downgrade link and the stale Mac-password step are
    /// gone (elevation was removed with the daemon mode).
    func testErrorHelpTellsTheTruth() throws {
        let dialog = try Self.source("PathChanger/UI/ErrorDialogView.swift")
        XCTAssertFalse(dialog.contains("github.com/PathChanger"), "stale org/repo path")
        XCTAssertFalse(dialog.contains("ipsw.me"), "obsolete downgrade link")
        XCTAssertFalse(dialog.contains("Mac password"), "stale privilege text")
        XCTAssertFalse(dialog.contains("doronz88"), "external dependency repo is not PathChanger help")
        XCTAssertTrue(dialog.contains("github.com/abyssbugg/PathChanger"),
                      "help links name the real repository")
    }

    func testTheSettingsWindowDocumentationLinkNamesPathChanger() throws {
        let settings = try Self.source("PathChanger/UI/SettingsView.swift")
        XCTAssertFalse(settings.contains("doronz88/pymobiledevice3"),
                       "the Documentation link must not point at the dependency repo")
        XCTAssertTrue(settings.contains("github.com/abyssbugg/PathChanger"))
    }

    /// Dead prototypes leave the shipping target (F-26): the four unmounted panels are
    /// gone, and the live files no longer carry their dead declarations.
    func testDeadPrototypeFilesAreGone() {
        for path in [
            "PathChanger/UI/SidebarView.swift",
            "PathChanger/UI/InspectorPanel.swift",
            "PathChanger/UI/DeviceListView.swift",
            "PathChanger/UI/FloatingControlPanel.swift",
        ] {
            XCTAssertFalse(Self.fileExists(path), "\(path) is an unmounted prototype")
        }
    }

    func testLiveFilesNoLongerCarryDeadDeclarations() throws {
        let chrome = try Self.source("PathChanger/UI/OrganicChrome.swift")
        XCTAssertFalse(chrome.contains("struct OrganicRail"))
        XCTAssertFalse(chrome.contains("struct OrganicTelemetryBar"))
        XCTAssertFalse(chrome.contains("enum RailPanel"))
        XCTAssertTrue(chrome.contains("struct OrganicTitleBar"), "the live title bar stays")
        XCTAssertTrue(chrome.contains("struct TunnelPillFace"), "the live pill face stays")

        let content = try Self.source("PathChanger/UI/ContentView.swift")
        XCTAssertFalse(content.contains("IOS18WarningBanner"), "the unmounted banner is gone")
        XCTAssertTrue(content.contains("IOS18WarningDialogView"), "the mounted dialog stays")

        let dialog = try Self.source("PathChanger/UI/ErrorDialogView.swift")
        XCTAssertFalse(dialog.contains("struct ErrorDialogView:"), "the legacy dialog is unmounted")
        XCTAssertFalse(dialog.contains("DeveloperModeGuideSheet"))
        XCTAssertFalse(dialog.contains("struct StepRow"))
        XCTAssertTrue(dialog.contains("struct EnhancedErrorDialogView"), "the mounted dialog stays")
        XCTAssertTrue(dialog.contains("struct IOS18WarningDialogView"), "the mounted dialog stays")
    }
}

// MARK: - Accessibility stubs become real or leave (F-26)

final class AccessibilityStubRemovalTests: XCTestCase {
    private static func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// The identifier/label/hint tables, focus manager, shortcut table and contrast
    /// stubs had zero production call sites and described a UI that does not exist.
    func testDeadAccessibilityDeclarationsAreGone() throws {
        let source = try Self.source("PathChanger/UI/Accessibility.swift")
        for dead in [
            "AccessibilityIdentifiers", "AccessibilityLabels", "AccessibilityHints",
            "FocusManager", "KeyboardShortcuts", "meetsContrastRatio", "highContrast",
            "accessibleButton", "accessibleStatus", "accessibleControl",
            "accessibleSection", "accessibilityGrouped",
        ] {
            XCTAssertFalse(source.contains(dead), "\(dead) is dead code")
        }
        XCTAssertTrue(source.contains("AccessibilityAnnouncer"), "the announcer stays")
    }

    /// ToastManager feeds the mounted toast overlay; each toast must reach VoiceOver.
    @MainActor
    func testToastManagerAnnouncesEachToast() {
        let manager = ToastManager.shared
        var announced: [Toast] = []
        let previous = manager.announceToast
        manager.announceToast = { announced.append($0) }
        defer {
            manager.announceToast = previous
            manager.dismissAll()
        }
        let toast = Toast(type: .success, message: "Lane wiring check")
        manager.show(toast)
        XCTAssertEqual(announced, [toast])
    }
}
