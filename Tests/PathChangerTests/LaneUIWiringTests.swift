//
//  LaneUIWiringTests.swift
//  PathChangerTests
//
//  Lane L-ui (F-15/F-26): mounted-UI wiring assertions and pure decision tests.
//  Source-string checks follow the established UIComponentTests pattern; behavior
//  that can be tested headlessly is tested as values, not strings.
//

import AppKit
import SwiftUI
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

    /// AUDIT-08: an unconfirmed Stop must visibly render its localized short warning label
    /// beside Start and still fit OrganicTitleBar within WindowLayout.minimumContentSize.
    @MainActor
    func testTunnelPillFaceRendersUnconfirmedStopStatusVisually() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures rendered SwiftUI title bar and localized warning copy in the app host.")
        let confirmed = TunnelPillModel.resolve(
            isRunning: false, requiresLocationQuitDecision: false,
            isWaitingForDevice: false, isStarting: false, isError: false,
            isAutoReconnecting: false, hasSelectedDevice: true,
            stopUnconfirmed: false
        )
        let unconfirmed = TunnelPillModel.resolve(
            isRunning: false, requiresLocationQuitDecision: false,
            isWaitingForDevice: false, isStarting: false, isError: false,
            isAutoReconnecting: false, hasSelectedDevice: true,
            stopUnconfirmed: true, retryRemaining: 2, retryBudget: 3
        )
        let unconfirmedFace = TunnelPillFace(model: unconfirmed)
        let expectedShortWarning = L10n.text("tunnel.pill.stopUnconfirmedShort", "Stop unconfirmed")
        let expectedShortStart = L10n.text("tunnel.pill.startShort", "Start")
        XCTAssertEqual(
            unconfirmedFace.pillStatusText,
            expectedShortWarning,
            "TunnelPillFace must display the localized unconfirmed-stop warning text, not a generic or wrong label"
        )
        XCTAssertEqual(
            unconfirmedFace.pillActionText,
            expectedShortStart,
            "TunnelPillFace must pair the unconfirmed-stop warning with the compact Start label"
        )
        XCTAssertEqual(
            unconfirmed.accessibilityValue,
            L10n.text("tunnel.pill.stopUnconfirmed", "Stop requested — disconnection not confirmed."),
            "VoiceOver accessibilityValue must preserve the full unconfirmed-stop explanation"
        )
        let chrome = try Self.source("OrganicChrome.swift")
        let faceStart = try XCTUnwrap(chrome.range(of: "struct TunnelPillFace: View {"))
        let faceBody = String(chrome[faceStart.lowerBound...])
        XCTAssertTrue(faceBody.contains("Text(pillStatusText)"), "TunnelPillFace must render pillStatusText directly")
        XCTAssertTrue(faceBody.contains("if let action = pillActionText"), "TunnelPillFace must render pillActionText directly")

        let confirmedWidth = NSHostingView(rootView: TunnelPillFace(model: confirmed)).fittingSize.width
        let unconfirmedWidth = NSHostingView(rootView: unconfirmedFace).fittingSize.width
        XCTAssertGreaterThan(
            unconfirmedWidth,
            confirmedWidth + 40,
            "unconfirmed Stop face (\(unconfirmedWidth) pt) must show warning text beside Start, not only Start tunnel (\(confirmedWidth) pt)"
        )

        // Derive the width ceiling directly from WindowLayout.minimumContentSize and the real
        // OrganicTitleBar chrome rather than a magic constant.
        let state = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        state.selectedDevice = Device(
            id: "00000000-0000000000000001",
            displayName: "Test iPhone 16 Pro",
            connectionType: .wifi,
            productVersion: "18.2"
        )
        let titleBar = OrganicTitleBar(
            appState: state,
            showDeviceMenu: .constant(false),
            showSettings: .constant(false),
            appearanceRaw: .constant(OrganicAppearance.light.rawValue),
            onRefresh: {}
        )
        .overridingTunnelPillModel(unconfirmed)
        .environmentObject(state)
        .environmentObject(TunneldManager.shared)
        let titleBarWidth = NSHostingView(rootView: titleBar).fittingSize.width
        XCTAssertLessThanOrEqual(
            titleBarWidth,
            WindowLayout.minimumContentSize.width,
            "OrganicTitleBar with unconfirmed Stop (\(titleBarWidth) pt) must fit within WindowLayout.minimumContentSize.width (\(WindowLayout.minimumContentSize.width) pt)"
        )
    }

    /// AUDIT-08: behavioral UI test sending real AppKit mouse clicks to TunnelPillControl when
    /// no device is selected, proving Retry Disconnect activates while the disabled pill ignores clicks.
    @MainActor
    func testRetryDisconnectStaysEnabledAndActivatableWhenPillIsDisabled() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Mounts TunnelPillControl in a live TestAppWindow to dispatch real AppKit click events.")
        let unconfirmedNoDevice = TunnelPillModel.resolve(
            isRunning: false, requiresLocationQuitDecision: false,
            isWaitingForDevice: false, isStarting: false, isError: false,
            isAutoReconnecting: false, hasSelectedDevice: false,
            stopUnconfirmed: true, retryRemaining: 2, retryBudget: 3
        )
        XCTAssertFalse(unconfirmedNoDevice.isEnabled, "precondition: tunnel pill is disabled with no selected device")
        XCTAssertNotNil(unconfirmedNoDevice.retryDisconnectTitle, "precondition: Retry Disconnect is shown")

        var primaryTapped = false
        var retryTapped = false
        MapOverlayFrames.frames = [:]
        let size = CGSize(width: 420, height: 140)
        let controlHost = NSHostingView(
            rootView: TunnelPillControl(
                model: unconfirmedNoDevice,
                isTunnelPillEnabled: unconfirmedNoDevice.isEnabled,
                helpText: unconfirmedNoDevice.statusText,
                onPrimaryAction: { primaryTapped = true },
                onRetryDisconnect: { retryTapped = true }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        let window = TestAppWindow.make(size: size)
        window.isReleasedWhenClosed = false
        window.contentView = controlHost
        defer { window.close() }

        await TestAppWindow.settle(window, controlHost, size: size) {
            MapOverlayFrames.frames["tunnel.pill"] != nil
                && MapOverlayFrames.frames["tunnel.retryDisconnect"] != nil
        }

        let pillFrame = try XCTUnwrap(MapOverlayFrames.frames["tunnel.pill"], "expected tunnel.pill frame")
        let retryFrame = try XCTUnwrap(MapOverlayFrames.frames["tunnel.retryDisconnect"], "expected tunnel.retryDisconnect frame")
        XCTAssertGreaterThan(retryFrame.width, 0)
        XCTAssertGreaterThan(retryFrame.height, 0)

        // Clicking the disabled tunnel pill must NOT fire onPrimaryAction.
        Self.sendClick(atTopLeftPoint: CGPoint(x: pillFrame.midX, y: pillFrame.midY), in: window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(primaryTapped, "disabled tunnel.pill must ignore clicks when no device is selected")

        // Clicking Retry Disconnect MUST fire onRetryDisconnect even though tunnel.pill is disabled.
        XCTAssertGreaterThan(retryFrame.midY, pillFrame.maxY - 2,
                             "Retry Disconnect (\(retryFrame)) should sit below tunnel.pill (\(pillFrame))")
        Self.sendClick(atTopLeftPoint: CGPoint(x: retryFrame.midX, y: retryFrame.midY), in: window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(
            retryTapped,
            "Retry Disconnect must activate on click even when tunnel.pill is disabled (pill=\(pillFrame), retry=\(retryFrame))"
        )
        XCTAssertFalse(primaryTapped, "clicking Retry Disconnect must not fire the disabled tunnel.pill action")
    }

    /// AUDIT-08: `TunnelPillControl` attaches the Retry Disconnect overlay after `.disabled(!isTunnelPillEnabled)`
    /// and `OrganicTitleBar` wires `appState.retryStopDisconnect()`.
    func testRetryDisconnectOverlayIsOutsideTunnelPillDisabledModifier() throws {
        let chrome = try Self.source("OrganicChrome.swift")
        let controlStart = try XCTUnwrap(chrome.range(of: "struct TunnelPillControl: View {"))
        let controlEnd = try XCTUnwrap(chrome.range(of: "struct TunnelPillFace: View {", range: controlStart.upperBound..<chrome.endIndex))
        let codeLines = chrome[controlStart.lowerBound..<controlEnd.lowerBound]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        let disabledIndex = try XCTUnwrap(codeLines.firstIndex(of: ".disabled(!isTunnelPillEnabled)"))
        let pillIdIndex = try XCTUnwrap(codeLines.firstIndex(of: ".accessibilityIdentifier(\"tunnel.pill\")"))
        let retryOverlayIndex = try XCTUnwrap(codeLines.firstIndex(where: { $0.hasPrefix(".overlay(alignment: .bottomTrailing)") }))
        let retryIdIndex = try XCTUnwrap(codeLines.firstIndex(of: ".accessibilityIdentifier(\"tunnel.retryDisconnect\")"))
        XCTAssertLessThan(disabledIndex, retryOverlayIndex,
                          "Retry Disconnect overlay must be attached after .disabled(!isTunnelPillEnabled)")
        XCTAssertLessThan(pillIdIndex, retryOverlayIndex,
                          "Retry Disconnect overlay must be attached after tunnel.pill accessibility modifiers")
        XCTAssertLessThan(retryOverlayIndex, retryIdIndex)

        let barStart = try XCTUnwrap(chrome.range(of: "private var tunnelButton: some View {"))
        let barEnd = try XCTUnwrap(chrome.range(of: "private func handleTunnelPillAction()", range: barStart.upperBound..<chrome.endIndex))
        let barBody = String(chrome[barStart.lowerBound..<barEnd.lowerBound])
        XCTAssertTrue(barBody.contains("TunnelPillControl("))
        XCTAssertTrue(barBody.contains("onRetryDisconnect: { Task { await appState.retryStopDisconnect() } }"))
    }

    @MainActor
    private static func sendClick(atTopLeftPoint point: CGPoint, in window: NSWindow) {
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let windowPoint = NSPoint(x: point.x, y: contentHeight - point.y)
        let now = ProcessInfo.processInfo.systemUptime
        if let mouseDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: now,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ) {
            window.sendEvent(mouseDown)
        }
        if let mouseUp = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: windowPoint,
            modifierFlags: [],
            timestamp: now + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0.0
        ) {
            window.sendEvent(mouseUp)
        }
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
    /// UX-4: the window is gone; its controls moved to the panel, still without the dead ones.
    func testTheSettingsPanelDropsControlsThatControlledNothing() throws {
        let settings = try Self.source("PathChanger/UI/OrganicSettingsSheet.swift")
            + Self.source("PathChanger/UI/SettingsPanelSections.swift")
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

    /// The Settings panel's shortcut list must only name shortcuts that exist (UX-4: the list
    /// is `AppShortcut`, which the menus attach; see SettingsMergeTests).
    func testTheSettingsPanelListsOnlyRealShortcuts() throws {
        let strings = try Self.source("PathChanger/Resources/en.lproj/Localizable.strings")
        XCTAssertFalse(strings.contains("Toggle sidebar"),
                       "there is no sidebar and no ⌘⇧S shortcut")
        XCTAssertFalse(strings.contains("Increase simulation speed"),
                       "no ⌘⌥↑/↓ speed shortcuts exist")
        XCTAssertEqual(AppShortcut.setLocation.symbol, "⌘L", "real shortcuts stay listed")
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

    func testTheSettingsPanelDocumentationLinkNamesPathChanger() throws {
        let settings = try Self.source("PathChanger/UI/SettingsPanelSections.swift")
        XCTAssertFalse(settings.contains("doronz88/pymobiledevice3"),
                       "the Documentation link must not point at the dependency repo")
        XCTAssertTrue(settings.contains("github.com/abyssbugg/PathChanger"))
    }

    /// AUDIT-22: README, CONTRIBUTING, DEPLOYMENT docs, and ADRs must not instruct
    /// retired commands or contradict the remediated codebase.
    func testPublicAndDeploymentDocsAvoidRetiredCommandsAndContradictions() throws {
        let readme = try Self.source("README.md")
        XCTAssertFalse(readme.contains("`fix/production-remediation`) is pending owner merge"),
                       "README must reflect that production-remediation already merged into main")
        let testingStart = try XCTUnwrap(readme.range(of: "## Testing"))
        let testingEnd = try XCTUnwrap(readme.range(of: "## Verification", range: testingStart.upperBound..<readme.endIndex))
        let testingSection = String(readme[testingStart.lowerBound..<testingEnd.lowerBound])
        XCTAssertTrue(testingSection.contains("docs/test-gates.md"),
                      "README Testing section must link docs/test-gates.md")
        XCTAssertTrue(testingSection.contains("via FlowDeck"),
                      "README Testing section must direct local runs through FlowDeck")
        XCTAssertTrue(testingSection.contains("PATHCHANGER_RUN_DEVICE_TESTS=1"),
                      "README Testing section must name device-test opt-in")
        XCTAssertTrue(testingSection.contains("PATHCHANGER_RUN_PRIVILEGED_TESTS=1"),
                      "README Testing section must name privileged-test opt-in")

        let contributing = try Self.source("CONTRIBUTING.md")
        XCTAssertFalse(contributing.contains("swiftlint lint --strict"),
                       "CONTRIBUTING must point contributors to scripts/lint.sh, not swiftlint --strict")
        XCTAssertTrue(contributing.contains("scripts/lint.sh"),
                      "CONTRIBUTING must document scripts/lint.sh")
        XCTAssertTrue(contributing.contains("PATHCHANGER_MANAGED_RUNTIME_PRESENT=1 flowdeck test -w PathChanger.xcodeproj -s PathChanger"),
                      "CONTRIBUTING full local FlowDeck gate example must set PATHCHANGER_MANAGED_RUNTIME_PRESENT=1")
        XCTAssertTrue(contributing.contains("~2,200 tests"),
                      "CONTRIBUTING suite count must match README (~2,200 tests)")
        XCTAssertTrue(contributing.contains("SwiftPM-only"),
                      "CONTRIBUTING must label scripts/coverage.sh as SwiftPM-only")
        XCTAssertTrue(contributing.contains("PATHCHANGER_RUN_PRIVILEGED_TESTS=1"),
                      "CONTRIBUTING must name both device and privileged opt-ins")
        XCTAssertFalse(contributing.contains("detect unsupported iOS versions"),
                       "CONTRIBUTING example must not contradict iOS 18+ caution-only policy")
        let nonCaveatSwiftTestLines = contributing
            .components(separatedBy: .newlines)
            .filter { $0.contains("swift test") && !$0.contains("Plain `swift test` runs outside the app bundle") }
        XCTAssertTrue(nonCaveatSwiftTestLines.isEmpty,
                      "CONTRIBUTING must not recommend swift test anywhere (inline or fenced): \(nonCaveatSwiftTestLines)")

        let secChecklist = try Self.source("DEPLOYMENT/03_SECURITY_VERIFICATION_CHECKLIST.md")
        XCTAssertFalse(secChecklist.contains("GPS coordinates not persisted to disk"),
                       "DEPLOYMENT/03 must accurately document saved favorites/routes and 0o600 helper.json")
        XCTAssertFalse(secChecklist.contains("AUDIT-15") || secChecklist.contains("BL-018"),
                       "DEPLOYMENT/03 must describe gaps in plain language without undefined internal tracker IDs")
        XCTAssertTrue(secChecklist.contains("parenthesized decimal") && secChecklist.contains("lat=+37.5") && secChecklist.contains("(37, -122)"),
                      "DEPLOYMENT/03 must state Logger.swift redaction limits for integer pairs and leading '+' signed labeled values")
        XCTAssertFalse(secChecklist.contains("MultipeerConnectivity: ✓ TLS encrypted"),
                       "DEPLOYMENT/03 must reflect that the macOS companion host was removed (F-05)")
        XCTAssertFalse(secChecklist.contains("Only encrypts local transit (MultipeerConnectivity)"),
                       "DEPLOYMENT/03 export compliance must not claim MultipeerConnectivity encryption")
        XCTAssertFalse(secChecklist.contains("via Xcode or FlowDeck"),
                       "DEPLOYMENT/03 canonical local verification must specify FlowDeck")
        XCTAssertTrue(secChecklist.contains("PATHCHANGER_RUN_PRIVILEGED_TESTS=1"),
                      "DEPLOYMENT/03 must name both device and privileged opt-ins")

        let signingGuide = try Self.source("DEPLOYMENT/02_CODE_SIGNING_PROCEDURES.md")
        XCTAssertFalse(signingGuide.contains("AUDIT-06") || signingGuide.contains("BL-001"),
                       "DEPLOYMENT/02 must describe gaps in plain language without undefined internal tracker IDs")
        XCTAssertFalse(signingGuide.contains("./build/PathChanger.app"),
                       "DEPLOYMENT/02 packaging and script examples must use the signed archive app, not stale ./build/PathChanger.app")
        XCTAssertFalse(signingGuide.contains("scripts/build-app-bundle.sh"),
                       "DEPLOYMENT/02 must reference root build-app-bundle.sh, not non-existent scripts/build-app-bundle.sh")
        XCTAssertFalse(signingGuide.contains("--password <app-specific-password"),
                       "DEPLOYMENT/02 store-credentials examples must omit --password so notarytool prompts interactively")
        let step4Start = try XCTUnwrap(signingGuide.range(of: "### Step 4: Build for Distribution"))
        let step5Start = try XCTUnwrap(signingGuide.range(of: "### Step 5: Code Sign the App", range: step4Start.upperBound..<signingGuide.endIndex))
        let step4Body = String(signingGuide[step4Start.lowerBound..<step5Start.lowerBound])
        XCTAssertTrue(step4Body.contains("require the `xcodebuild archive` bundle"),
                      "DEPLOYMENT/02 Step 4 must state explicitly that manual Steps 5-6 and Notarization require the xcodebuild archive output")
        let step6Start = try XCTUnwrap(signingGuide.range(of: "### Step 6: Verify Code Signature", range: step5Start.upperBound..<signingGuide.endIndex))
        let step5Body = String(signingGuide[step5Start.lowerBound..<step6Start.lowerBound])
        XCTAssertFalse(step5Body.contains("codesign --deep"),
                       "DEPLOYMENT/02 Step 5 must not instruct Apple-deprecated codesign --deep")
        XCTAssertTrue(step5Body.contains("set -euo pipefail"),
                      "DEPLOYMENT/02 Step 5 must fail fast so nested signing failures cannot go unnoticed")
        XCTAssertTrue(step5Body.contains("./PathChanger.xcarchive/Products/Applications/PathChanger.app"),
                      "DEPLOYMENT/02 Step 5 must target the app bundle produced by Step 4's archive")
        XCTAssertFalse(step5Body.contains("notarytool submit \\\n  --keychain-profile pathchanger-notary \\\n  \"$APP\""),
                       "DEPLOYMENT/02 Step 5 must not submit a raw .app bundle directly to notarytool submit")
        XCTAssertTrue(step5Body.contains("ditto -c -k --keepParent \"$APP\" PathChanger.zip") && step5Body.contains("notarytool submit PathChanger.zip"),
                      "DEPLOYMENT/02 Step 5 notarization example must zip $APP before notarytool submit")
        let step6End = signingGuide.range(of: "## Notarization Process", range: step6Start.upperBound..<signingGuide.endIndex)?.lowerBound ?? signingGuide.endIndex
        let step6Body = String(signingGuide[step6Start.lowerBound..<step6End])
        XCTAssertTrue(step6Body.contains("codesign --verify --deep --strict"),
                      "DEPLOYMENT/02 Step 6 must recursively verify nested signatures")
        let notarizationStep2Start = try XCTUnwrap(signingGuide.range(of: "### Step 2: Create Notarization-Ready App"))
        let notarizationStep3Start = try XCTUnwrap(signingGuide.range(of: "### Step 3: Submit for Notarization", range: notarizationStep2Start.upperBound..<signingGuide.endIndex))
        let notarizationStep2Body = String(signingGuide[notarizationStep2Start.lowerBound..<notarizationStep3Start.lowerBound])
        XCTAssertTrue(notarizationStep2Body.contains("-srcfolder \"$APP\"") && notarizationStep2Body.contains("ditto -c -k --keepParent \\\n  \"$APP\""),
                      "DEPLOYMENT/02 Notarization Step 2 DMG and ZIP commands must package the signed $APP archive bundle")

        let adr002 = try Self.source("docs/adr/002-actor-based-caching.md")
        XCTAssertFalse(adr002.contains("rather than the actor/TTL design described below"),
                       "ADR-002 must accurately note that actor DeviceCache is still used by DeviceManager")
        XCTAssertFalse(adr002.contains("DeviceCache.swift"),
                       "ADR-002 must not reference non-existent DeviceCache.swift")
        XCTAssertTrue(adr002.contains("`actor DeviceCache` (`PathChanger/Device/DeviceManager.swift`)"),
                      "ADR-002 must positively point to actor DeviceCache in DeviceManager.swift")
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

// MARK: - UX-4 (D-UX5): the Settings window is merged into the in-window panel

/// Source checks for the merge; they read the files, so they fail on assertions before it.
final class SettingsMergeSourceTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// A missing file reads as empty, so a check on it fails on its assertion.
    private static func source(_ relativePath: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    private static func block(_ text: String, after marker: String, lines count: Int) -> String {
        guard let start = text.range(of: marker) else { return "" }
        return text[start.lowerBound...].split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(count).joined(separator: "\n")
    }

    func testThereIsNoSettingsSceneSettingsViewOrSettingsLink() throws {
        let app = Self.source("PathChanger/PathChangerApp.swift")
        XCTAssertFalse(app.isEmpty, "harness: the app source was read")
        XCTAssertNil(app.range(of: #"(?m)^\s*Settings\s*\{"#, options: .regularExpression), "no separate Settings scene")
        XCTAssertFalse(app.contains("SettingsView("), "the old window is not mounted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("PathChanger/UI/SettingsView.swift").path))
        let files = try FileManager.default.subpathsOfDirectory(atPath: Self.root.appendingPathComponent("PathChanger").path)
            .filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThan(files.count, 40, "harness: the app sources were listed")
        let linking = files.filter { Self.source("PathChanger/" + $0).contains("SettingsLink") }
        XCTAssertEqual(linking, [], "nothing links the removed Settings window")
    }

    /// The app menu's Settings… (⌘,) shows the panel; it stays enabled while the panel is shown.
    func testCommandCommaShowsTheSettingsPanel() {
        let command = Self.block(Self.source("PathChanger/PathChangerApp.swift"), after: "CommandGroup(replacing: .appSettings)", lines: 6)
        XCTAssertTrue(command.contains("appState.isSettingsPanelShown = true"), "⌘, sets the panel flag")
        XCTAssertTrue(command.contains(".appShortcut(.openSettings)"), "Settings… carries ⌘,")
        XCTAssertFalse(command.contains(".disabled("), "⌘, is not switched off behind the panel")
        XCTAssertTrue(Self.source("PathChanger/UI/ContentView.swift").contains(".mirrorsSettingsPanel($showSettings, flag: $appState.isSettingsPanelShown)"), "the window mirrors the flag")
        let sync = Self.block(Self.source("PathChanger/UI/SettingsPanelSections.swift"), after: "func mirrorsSettingsPanel(", lines: 7)
        XCTAssertTrue(sync.contains("flag.wrappedValue = isShown"), "the panel reports that it is shown")
        XCTAssertTrue(sync.contains("if isShown != shown.wrappedValue { shown.wrappedValue = isShown }"), "the window shows the panel when the flag is set")
    }

    /// The menus attach every shortcut through `AppShortcut`, the list the panel shows.
    func testTheMenusAttachEveryShortcutThroughTheListedSet() {
        let app = Self.source("PathChanger/PathChangerApp.swift")
        XCTAssertFalse(app.contains(".keyboardShortcut("), "no shortcut outside the listed set")
        for name in ["setLocation", "clearLocation", "refreshDevices", "startSimulation", "pauseSimulation", "stopSimulation", "openSettings"] {
            XCTAssertEqual(app.components(separatedBy: ".appShortcut(.\(name))").count - 1, 1, "\(name) is attached once")
        }
        XCTAssertTrue(Self.source("PathChanger/UI/SettingsPanelSections.swift").contains("ForEach(AppShortcut.allCases"), "the panel lists the attached set")
    }

    /// The panel's tunnel buttons go through the old window's paths (UX-4: same methods).
    func testThePanelTunnelActionsForwardToTheOldWindowPaths() {
        let sections = Self.source("PathChanger/UI/SettingsPanelSections.swift")
        let adapter = Self.block(sections, after: "struct AppSettingsTunnelActions", lines: 9)
        for line in [
            "var requiresLocationQuitDecision: Bool { appState.requiresLocationQuitDecision }",
            "func stopTunnel() { tunnel.stopTunnel() }",
            "func stopTunnelReconnect() { appState.stopTunnelReconnect() }",
            "func reconnectTunnel() async { await appState.reconnectTunnel() }",
            "func startSelectedTunnel() async { await appState.startSelectedTunnel() }"
        ] {
            XCTAssertTrue(adapter.contains(line), "adapter forwards: \(line)")
        }
        XCTAssertTrue(sections.contains("control.press(tunnelControlActions) == .confirmStop"), "the button presses through the model")
        XCTAssertTrue(sections.contains("SettingsTunnelControl.confirmStop(tunnelControlActions)"), "the confirmation stops through the model")
    }

    /// About reads the bundle and names the supported iOS; nothing hard-codes a version.
    func testAboutReadsTheBundleAndSaysIOS17OrLater() {
        let sections = Self.source("PathChanger/UI/SettingsPanelSections.swift")
        XCTAssertTrue(sections.contains("\"CFBundleShortVersionString\""))
        XCTAssertTrue(sections.contains("\"CFBundleVersion\""))
        XCTAssertTrue(sections.contains("Text(AppVersionInfo.current.display)"), "the About row shows the bundle's version")
        XCTAssertFalse(sections.contains("1.0.0"), "no hard-coded version")
        XCTAssertTrue(sections.contains("github.com/abyssbugg/PathChanger"), "the Documentation link")
        let english = Self.source("PathChanger/Resources/en.lproj/Localizable.strings")
        XCTAssertTrue(english.contains("\"settingsPanel.iosSupport.value\" = \"iOS 17 or later\";"))
        XCTAssertFalse(Self.source("PathChanger/UI/OrganicSettingsSheet.swift").contains("iOS 15"))
    }

    /// Every key the panel reads exists in English and Japanese, and the Japanese is translated.
    func testEveryPanelKeyIsLocalizedInEnglishAndJapanese() throws {
        let helper = Self.source("PathChanger/Core/LocalizationHelper.swift")
        let pattern = try NSRegularExpression(pattern: #"NSLocalizedString\("(settingsPanel\.[A-Za-z.]+)""#)
        let keys = pattern.matches(in: helper, range: NSRange(helper.startIndex..., in: helper))
            .compactMap { Range($0.range(at: 1), in: helper).map { String(helper[$0]) } }
        XCTAssertGreaterThanOrEqual(keys.count, 30, "harness: the panel keys were found")
        let english = Self.source("PathChanger/Resources/en.lproj/Localizable.strings")
        let japanese = Self.source("PathChanger/Resources/ja.lproj/Localizable.strings")
        var problems: [String] = []
        for key in keys {
            let inEnglish = Self.value(of: key, in: english), inJapanese = Self.value(of: key, in: japanese)
            if inEnglish == nil || inJapanese == nil || inEnglish == inJapanese { problems.append(key) }
        }
        XCTAssertEqual(problems, [], "keys missing in en or ja, or not translated")
    }

    private static func value(of key: String, in strings: String) -> String? {
        guard let line = strings.split(separator: "\n").first(where: { $0.hasPrefix("\"\(key)\" = ") }) else { return nil }
        return String(line.dropFirst(key.count + 5))
    }
}

// MARK: - Settings panel tunnel button, About and shortcuts (UX-4) as values

/// Records which call the panel's tunnel button made.
@MainActor
private final class RecordingTunnelActions: SettingsTunnelActions {
    var requiresLocationQuitDecision = false
    private(set) var calls: [String] = []
    var asyncCall: XCTestExpectation?

    func stopTunnel() { calls.append("stopTunnel") }
    func stopTunnelReconnect() { calls.append("stopTunnelReconnect") }
    func reconnectTunnel() async {
        calls.append("reconnectTunnel")
        asyncCall?.fulfill()
    }
    func startSelectedTunnel() async {
        calls.append("startSelectedTunnel")
        asyncCall?.fulfill()
    }
}

@MainActor
final class SettingsTunnelControlTests: XCTestCase {
    /// The removed window's order: running wins, then reconnecting, starting, error, else Start.
    func testTheButtonFollowsTheRemovedWindowsOrder() {
        typealias Control = SettingsTunnelControl
        XCTAssertEqual(Control.resolve(isRunning: true, isAutoReconnecting: true, isStarting: true, isError: true), .stop)
        XCTAssertEqual(Control.resolve(isRunning: false, isAutoReconnecting: true, isStarting: true, isError: true), .stopReconnecting)
        XCTAssertEqual(Control.resolve(isRunning: false, isAutoReconnecting: false, isStarting: true, isError: true), .starting)
        XCTAssertEqual(Control.resolve(isRunning: false, isAutoReconnecting: false, isStarting: false, isError: true), .reconnect)
        XCTAssertEqual(Control.resolve(isRunning: false, isAutoReconnecting: false, isStarting: false, isError: false), .start)
    }

    func testStopStopsTheTunnelWhenNoLocationIsHeld() {
        let actions = RecordingTunnelActions()
        XCTAssertEqual(SettingsTunnelControl.stop.press(actions), .done)
        XCTAssertEqual(actions.calls, ["stopTunnel"])
    }

    /// With a location held, Stop asks first and calls nothing; the confirmation then stops.
    func testStopAsksFirstWhileALocationIsHeld() {
        let actions = RecordingTunnelActions()
        actions.requiresLocationQuitDecision = true
        XCTAssertEqual(SettingsTunnelControl.stop.press(actions), .confirmStop)
        XCTAssertEqual(actions.calls, [], "nothing is stopped before the user confirms")
        SettingsTunnelControl.confirmStop(actions)
        XCTAssertEqual(actions.calls, ["stopTunnel"])
    }

    func testStopReconnectingStopsOnlyTheReconnect() {
        let actions = RecordingTunnelActions()
        XCTAssertEqual(SettingsTunnelControl.stopReconnecting.press(actions), .done)
        XCTAssertEqual(actions.calls, ["stopTunnelReconnect"])
    }

    func testStartingDoesNothing() {
        let actions = RecordingTunnelActions()
        XCTAssertEqual(SettingsTunnelControl.starting.press(actions), .done)
        XCTAssertEqual(actions.calls, [])
    }

    func testReconnectCallsAppStateReconnect() async {
        let actions = RecordingTunnelActions()
        let called = expectation(description: "reconnect")
        actions.asyncCall = called
        XCTAssertEqual(SettingsTunnelControl.reconnect.press(actions), .done)
        await fulfillment(of: [called], timeout: 2)
        XCTAssertEqual(actions.calls, ["reconnectTunnel"])
    }

    func testStartCallsAppStateStartSelectedTunnel() async {
        let actions = RecordingTunnelActions()
        let called = expectation(description: "start")
        actions.asyncCall = called
        XCTAssertEqual(SettingsTunnelControl.start.press(actions), .done)
        await fulfillment(of: [called], timeout: 2)
        XCTAssertEqual(actions.calls, ["startSelectedTunnel"])
    }

    /// The panel only shows Start when the tunnel is not running.
    func testStartIsNeverShownWhileTheTunnelRuns() {
        for reconnecting in [false, true] {
            for starting in [false, true] {
                for failed in [false, true] {
                    let control = SettingsTunnelControl.resolve(
                        isRunning: true, isAutoReconnecting: reconnecting, isStarting: starting, isError: failed)
                    XCTAssertEqual(control, .stop)
                }
            }
        }
    }
}

final class AppVersionInfoTests: XCTestCase {
    func testVersionAndBuildComeFromTheDictionary() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let info = AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "9.8.7", "CFBundleVersion": "654"])
        XCTAssertEqual(info.display, String(format: L10n.SettingsPanel.versionAndBuild, "9.8.7", "654"))
        XCTAssertTrue(info.display.contains("9.8.7"))
        XCTAssertTrue(info.display.contains("654"))
    }

    func testAVersionWithoutABuildShowsTheVersion() {
        XCTAssertEqual(AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "2.0"]).display, "2.0")
    }

    func testNoDictionaryReadsUnknown() {
        XCTAssertEqual(AppVersionInfo(infoDictionary: nil).display, L10n.SettingsPanel.unknownVersion)
    }

    func testCurrentReadsTheMainBundle() {
        let bundle = Bundle.main.infoDictionary
        XCTAssertEqual(AppVersionInfo.current, AppVersionInfo(infoDictionary: bundle))
        XCTAssertEqual(AppVersionInfo.current.version, bundle?["CFBundleShortVersionString"] as? String)
        XCTAssertEqual(AppVersionInfo.current.build, bundle?["CFBundleVersion"] as? String)
        XCTAssertNotNil(AppVersionInfo.documentationURL)
    }
}

final class AppShortcutListTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Each listed shortcut is attached exactly once in the menu commands, so the panel
    /// can never list a shortcut that does nothing.
    func testEveryListedShortcutIsAttachedExactlyOnce() throws {
        let app = try String(contentsOf: Self.root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        for shortcut in AppShortcut.allCases {
            let uses = app.components(separatedBy: ".appShortcut(.\(shortcut.rawValue))").count - 1
            XCTAssertEqual(uses, 1, "\(shortcut.rawValue) is attached \(uses) times")
        }
        XCTAssertEqual(app.components(separatedBy: ".appShortcut(").count - 1, AppShortcut.allCases.count, "no attachment outside the list")
    }

    func testTheSymbolsMatchTheMenu() {
        XCTAssertEqual(AppShortcut.setLocation.symbol, "⌘L")
        XCTAssertEqual(AppShortcut.clearLocation.symbol, "⌘K")
        XCTAssertEqual(AppShortcut.refreshDevices.symbol, "⌘R")
        XCTAssertEqual(AppShortcut.pauseSimulation.symbol, "⌘P")
        XCTAssertEqual(AppShortcut.stopSimulation.symbol, "⌘⎋")
        XCTAssertEqual(AppShortcut.openSettings.symbol, "⌘,")
        XCTAssertEqual(AppShortcut.startSimulation.symbol, "⌘" + L10n.SettingsPanel.spaceKey)
        XCTAssertTrue(AppShortcut.allCases.allSatisfy { $0.modifiers == .command })
    }
}

// MARK: - Diagnostics tunnel endpoint (UX-4b) and the command timeout's persistence

final class DiagnosticsTunnelEndpointTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ relativePath: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    private static func info(port: Int, interface: String?) -> TunnelInfo {
        TunnelInfo(rsdAddress: "fd7b:2c3a::1", rsdPort: port, mode: .wifi, interface: interface, processId: nil)
    }

    func testNoTunnelShowsNoEndpoint() {
        XCTAssertNil(TunnelEndpointLines(nil))
    }

    func testTheEndpointShowsAddressPortAndInterface() throws {
        let lines = try XCTUnwrap(TunnelEndpointLines(Self.info(port: 49152, interface: "utun4")))
        XCTAssertEqual(lines.address, String(format: L10n.Diagnostics.tunnelAddress, "fd7b:2c3a::1"))
        XCTAssertEqual(lines.port, String(format: L10n.Diagnostics.tunnelPort, "49152"))
        XCTAssertFalse(lines.port.contains("49,152") || lines.port.contains("49 152"), "the port is not digit-grouped")
        XCTAssertEqual(lines.interface, String(format: L10n.Diagnostics.tunnelInterface, "utun4"))
    }

    func testNoInterfaceShowsNoInterfaceLine() throws {
        XCTAssertNil(try XCTUnwrap(TunnelEndpointLines(Self.info(port: 62078, interface: nil))).interface)
    }

    /// The sheet reads the one tunnel owner and shows every line, read only.
    func testTheDiagnosticsSheetShowsTheEndpointLines() {
        let view = Self.source("PathChanger/UI/DiagnosticsView.swift")
        XCTAssertTrue(view.contains("@ObservedObject var tunnel: TunneldManager = .shared"))
        XCTAssertTrue(view.contains("if let endpoint = TunnelEndpointLines(tunnel.tunnelInfo) {"))
        for line in ["Text(L10n.Diagnostics.tunnelEndpoint)", "Text(endpoint.address)", "Text(endpoint.port)", "if let interface = endpoint.interface {", ".textSelection(.enabled)"] {
            XCTAssertTrue(view.contains(line), line)
        }
        let block = view.components(separatedBy: "private func tunnelEndpointLines(").dropFirst().first ?? ""
        XCTAssertFalse(block.prefix(800).contains("Button"), "read only")
    }

    func testTheEndpointStringsExistInEnglishAndJapanese() {
        let english = Self.source("PathChanger/Resources/en.lproj/Localizable.strings")
        let japanese = Self.source("PathChanger/Resources/ja.lproj/Localizable.strings")
        for key in ["tunnelEndpoint", "tunnelAddress", "tunnelPort", "tunnelInterface"] {
            let line = "\"diagnostics.\(key)\" = "
            let inEnglish = english.split(separator: "\n").first { $0.hasPrefix(line) }
            let inJapanese = japanese.split(separator: "\n").first { $0.hasPrefix(line) }
            XCTAssertNotNil(inEnglish, key)
            XCTAssertNotNil(inJapanese, key)
            XCTAssertNotEqual(inEnglish, inJapanese, key)
        }
    }
}

@MainActor
final class CommandTimeoutPersistenceTests: XCTestCase {
    /// The panel binds the shared settings and offers the default.
    func testThePanelBindsTheSharedCommandTimeout() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/OrganicSettingsSheet.swift"), encoding: .utf8)
        let sections = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/SettingsPanelSections.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("@ObservedObject var appSettings = AppSettings.shared"))
        XCTAssertTrue(sections.contains("selection: appSettings.commandTimeout,"))
        XCTAssertTrue(sections.contains("onSelect: { appSettings.commandTimeout = $0 }"))
        XCTAssertTrue(OrganicSettingsSheet.commandTimeoutChoices.contains(AppConstants.Timeout.defaultCommandTimeout))
    }

    /// A choice is written to the preferences store that the next launch's AppSettings reads.
    func testAChoiceIsStoredForTheNextLaunch() {
        let settings = AppSettings.shared
        let before = settings.commandTimeout
        defer { settings.commandTimeout = before }
        settings.commandTimeout = 45
        XCTAssertEqual(AppPreferences.store.double(forKey: "commandTimeout"), 45)
        settings.commandTimeout = 60
        XCTAssertEqual(AppPreferences.store.double(forKey: "commandTimeout"), 60)
    }
}
