//
//  PythonVersionGuidanceTests.swift
//  PathChangerTests
//
//  P1-2b (owner, 2026-12-01): the managed runtime needs Python 3.13. When no 3.13 is
//  found, or an existing runtime runs another version, the message says exactly what
//  to do: install Python 3.13 with Homebrew or pyenv, then press Install pymobiledevice3.
//

import AppKit
import SwiftUI
import XCTest
@testable import PathChanger

final class PythonVersionGuidanceTests: XCTestCase {
    private let instruction = PythonPathResolver.python313InstallInstruction

    func testInstructionNamesTheVersionAndBothInstallCommands() {
        for expected in ["Python 3.13", "brew install python@3.13", "pyenv install 3.13", "press Install pymobiledevice3"] {
            XCTAssertTrue(instruction.contains(expected), "'\(instruction)' should contain '\(expected)'")
        }
    }

    /// A runtime built on 3.14 (for example a fresh Homebrew install) is told what to do.
    func testUnsupportedRuntimeVersionGivesTheInstruction() throws {
        let resolverMessage = try XCTUnwrap(PythonResolverError.invalidPythonVersion("3.14.1").errorDescription)
        XCTAssertTrue(resolverMessage.contains("3.14.1"), resolverMessage)
        XCTAssertTrue(resolverMessage.contains(instruction), resolverMessage)

        let validation = DependencyValidator.mapPythonError(.invalidPythonVersion("3.14.1"))
        XCTAssertTrue(validation.message.contains("3.14.1"), validation.message)
        XCTAssertEqual(validation.suggestion, instruction)
    }

    func testMissingPythonGivesTheInstruction() {
        let validation = DependencyValidator.mapPythonError(.pythonNotFound)
        XCTAssertTrue(validation.message.contains("Python 3.13"), validation.message)
        XCTAssertEqual(validation.suggestion, instruction)
    }

    /// The runtime check reports the same Python problems; it gives the same instruction.
    func testRuntimeCheckGivesTheInstructionForPythonProblems() {
        for error in [PythonResolverError.pythonNotFound, .invalidPythonVersion("3.14.1")] {
            XCTAssertEqual(DependencyValidator.mapPmd3Error(error).suggestion, instruction, "\(error)")
        }
    }

    /// The startup dependency screen shows only ErrorItemView; it must show the instruction.
    func testDependencyScreenShowsTheInstruction() {
        let validation = DependencyValidator.mapPythonError(.invalidPythonVersion("3.14.1"))
        XCTAssertEqual(ErrorItemView(error: validation).suggestionText, instruction)
        let silent = DependencyValidator.ValidationError(type: .pythonMissing, message: "m", suggestion: "")
        XCTAssertNil(ErrorItemView(error: silent).suggestionText)
    }

    func testNoPython313CandidateGivesTheInstruction() {
        for candidates in [[], ["/opt/homebrew/opt/python@3.13/bin/python3.13"]] {
            XCTAssertThrowsError(
                try DependencyValidator.selectBootstrapPython(candidates, isExecutable: { _ in false })
            ) { error in
                XCTAssertTrue(error.localizedDescription.contains("No Python 3.13"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(self.instruction), error.localizedDescription)
            }
        }
    }

    func testFirstExecutableCandidateIsChosen() throws {
        let candidates = ["/a/python3", "/b/python3", "/c/python3"]
        XCTAssertEqual(
            try DependencyValidator.selectBootstrapPython(candidates, isExecutable: { $0 != "/a/python3" }),
            "/b/python3"
        )
    }
}

/// AUD2-4: the window showed the repair view only for `.invalid`, so Install (`.installing`)
/// swapped to the main UI mid-install, and the main UI's onAppear started a second validation
/// while the install ran. `showsRepairView` is now the one owner of the transition.
@MainActor
final class RepairProgressTests: XCTestCase {
    /// Holds the install open until the test opens it; opening first is safe.
    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false
        private(set) var entered = false
        func wait() async {
            entered = true
            if opened { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    private let missing = DependencyValidator.ValidationError(
        type: .pymobiledevice3Missing, message: "pymobiledevice3 is missing", suggestion: "Install it"
    )

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { await Task.yield() }
    }

    func testTheRepairViewStaysThroughInstallAndRecheckThenTheValidatorHandsBack() async {
        var results: [[DependencyValidator.ValidationError]] = [[missing], []]
        var shownDuringChecks: [Bool] = []
        let gate = Gate()
        var validator: DependencyValidator!
        validator = DependencyValidator(
            check: { shownDuringChecks.append(validator.showsRepairView); return results.removeFirst() },
            rebuild: { await gate.wait(); return "ok" }
        )
        await validator.validateAll()
        XCTAssertEqual(validator.validationStatus, .invalid)
        XCTAssertTrue(validator.showsRepairView)

        let install = Task { await validator.installLatestPymobiledevice3() }
        await settle { gate.entered }
        XCTAssertEqual(validator.validationStatus, .installing)
        XCTAssertTrue(validator.showsRepairView, "the repair view must stay up while installing")

        gate.open()
        await install.value
        XCTAssertEqual(shownDuringChecks, [false, true], "the recheck after install runs under the repair view")
        XCTAssertEqual(validator.validationStatus, .valid)
        XCTAssertFalse(validator.showsRepairView, "a passing recheck hands back to the normal UI")
    }

    func testNoSecondValidationOrInstallStartsWhileInstalling() async {
        var checks = 0
        let gate = Gate()
        let validator = DependencyValidator(
            check: { checks += 1; return checks == 1 ? [self.missing] : [] },
            rebuild: { await gate.wait(); return "ok" }
        )
        await validator.validateAll()
        let install = Task { await validator.installLatestPymobiledevice3() }
        await settle { gate.entered }

        await validator.validateAll()
        XCTAssertEqual(checks, 1, "no validation may start during an install")
        XCTAssertEqual(validator.validationStatus, .installing)
        XCTAssertTrue(validator.showsRepairView)
        let second = Task { await validator.installLatestPymobiledevice3() }
        await second.value
        XCTAssertEqual(validator.validationStatus, .installing, "a second install request is ignored")

        gate.open()
        await install.value
        XCTAssertEqual(checks, 2, "only the install's own recheck ran")
        XCTAssertEqual(validator.validationStatus, .valid)
    }

    func testAFailedInstallOrRecheckKeepsTheRepairView() async {
        var results: [[DependencyValidator.ValidationError]] = [[missing], [missing]]
        let validator = DependencyValidator(check: { results.removeFirst() }, rebuild: { "ok" })
        await validator.validateAll()
        await validator.installLatestPymobiledevice3()
        XCTAssertEqual(validator.validationStatus, .invalid)
        XCTAssertTrue(validator.showsRepairView)

        let failing = DependencyValidator(
            check: { [self.missing] },
            rebuild: { throw DependencyValidator.installerError("boom") }
        )
        await failing.validateAll()
        await failing.installLatestPymobiledevice3()
        XCTAssertEqual(failing.validationStatus, .invalid)
        XCTAssertTrue(failing.showsRepairView)
    }

    func testTheWindowReadsTheValidatorsOneDecision() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("if dependencyValidator.showsRepairView {"))
        XCTAssertFalse(app.contains("validationStatus == .invalid {"), "the window must not decide from one status")
    }
}

/// BUG-1 (owner, 2026-12-08): the welcome sheet and the map coach opened over the owner's
/// desktop while tests ran. The test host's preferences are an emptied suite, so both read
/// as never seen. The test host presents neither unless a test asks; on a real first launch
/// the coach waits until onboarding is finished.
@MainActor
final class FirstRunGuidanceTests: XCTestCase {
    private let suiteName = "tmp_rovodev.pathchanger.first-run-guidance"

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testTheTestHostNeverPresentsFirstRunGuidance() {
        let store = UserDefaults(suiteName: suiteName)!
        store.removePersistentDomain(forName: suiteName)
        XCTAssertEqual(FirstRunGuidance.resolved(store: store, isHostingTests: true), .hidden)
        XCTAssertFalse(FirstRunGuidance.hidden.presentsOnboarding)
        XCTAssertFalse(FirstRunGuidance.hidden.allowsCoach)

        let firstLaunch = FirstRunGuidance.resolved(store: store, isHostingTests: false)
        XCTAssertTrue(firstLaunch.presentsOnboarding, "a real first launch shows the welcome sheet")
        XCTAssertTrue(firstLaunch.allowsCoach)
        store.set(true, forKey: "onboardingCompleted")
        XCTAssertFalse(FirstRunGuidance.resolved(store: store, isHostingTests: false).presentsOnboarding)
    }

    func testADefaultAppStateInTheTestHostPresentsNoOnboarding() {
        let state = AppState(startBackgroundServices: false)
        XCTAssertFalse(state.showOnboarding)
        XCTAssertEqual(state.firstRunGuidance, .hidden)
    }

    func testATestCanAskForOnboarding() {
        let asked = FirstRunGuidance(presentsOnboarding: true, allowsCoach: true)
        let state = AppState(startBackgroundServices: false, firstRunGuidance: asked)
        XCTAssertTrue(state.showOnboarding)
        XCTAssertEqual(state.firstRunGuidance, asked)
    }

    func testTheCoachWaitsForOnboarding() {
        let firstRun = FirstRunGuidance(presentsOnboarding: true, allowsCoach: true)
        XCTAssertFalse(firstRun.showsCoach(dismissed: false, onboardingShown: true, standardLayout: true))
        XCTAssertTrue(firstRun.showsCoach(dismissed: false, onboardingShown: false, standardLayout: true))
        XCTAssertFalse(firstRun.showsCoach(dismissed: true, onboardingShown: false, standardLayout: true))
        XCTAssertFalse(firstRun.showsCoach(dismissed: false, onboardingShown: false, standardLayout: false))
        XCTAssertFalse(FirstRunGuidance.hidden.showsCoach(dismissed: false, onboardingShown: false, standardLayout: true))
    }

    /// The window opens the coach from the one decision, on appear and when the welcome
    /// sheet closes, and never starts with it open.
    func testTheWindowOpensTheCoachFromTheDecision() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("@State private var coachOpen = false"))
        XCTAssertFalse(view.contains("coachOpen = !dismissedCoach"), "the window must not decide alone")
        XCTAssertEqual(view.components(separatedBy: "appState.firstRunGuidance.showsCoach(").count - 1, 1)
        XCTAssertTrue(view.contains(".onChange(of: appState.showOnboarding) { _, _ in updateCoach() }"))
        XCTAssertEqual(view.components(separatedBy: "updateCoach()").count - 1, 3, "declared, on appear, when the sheet closes")
    }

    /// The header spans the sheet in one shade: its left edge matches its middle.
    func testTheOnboardingHeaderSpansTheSheet() throws {
        let host = NSHostingView(rootView: OnboardingView())
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 550)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let row = bitmap.pixelsHigh / 50
        let edge = try XCTUnwrap(bitmap.colorAt(x: 2, y: row)?.usingColorSpace(.deviceRGB))
        let middle = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: row)?.usingColorSpace(.deviceRGB))
        for (lhs, rhs) in [(edge.redComponent, middle.redComponent), (edge.greenComponent, middle.greenComponent),
                       (edge.blueComponent, middle.blueComponent), (edge.alphaComponent, middle.alphaComponent)] {
            XCTAssertEqual(lhs, rhs, accuracy: 0.02, "header edge \(edge) vs middle \(middle)")
        }
        XCTAssertGreaterThan(middle.alphaComponent, 0.9, "the header paints its background")
    }
}

/// BUG-2 (owner screenshot, 2026-12-08): the fixed 700x550 sheet cut the header icon and the Back /
/// Get Started buttons on the last page. Every page, in the room a minimum window (640), a large window
/// (1100) and a squeezed sheet (420) give it: the icon and the buttons sit fully inside the sheet, and the
/// sheet stays inside its room.
@MainActor
final class OnboardingSheetLayoutTests: XCTestCase {
    private let keys = ["onboarding.sheet", "onboarding.headerIcon", "onboarding.primary"]

    func testEveryPageKeepsItsIconAndButtonsInsideTheSheet() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        var problems: [String] = []
        for step in OnboardingStep.allCases {
            for room in [CGFloat(640), 1100, 420] {
                problems += await measure(step, room: room)
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    private func measure(_ step: OnboardingStep, room: CGFloat) async -> [String] {
        MapOverlayFrames.frames = [:]
        let size = CGSize(width: 900, height: room)
        let host = NSHostingView(rootView: OnboardingView(initialStep: step))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let wanted = keys + (step == .welcome ? [] : ["onboarding.back"])
        await TestAppWindow.settle(window, host, size: size) {
            wanted.allSatisfy { MapOverlayFrames.frames[$0] != nil }
        }
        let name = "\(step) in \(Int(room)) pt"
        guard let sheet = MapOverlayFrames.frames["onboarding.sheet"] else { return ["\(name): sheet not measured"] }
        var problems: [String] = []
        if sheet.height > room + 0.5 { problems.append("\(name): sheet is \(sheet.height) pt, taller than its room") }
        for key in wanted.dropFirst() {
            guard let frame = MapOverlayFrames.frames[key] else { problems.append("\(name): \(key) not measured"); continue }
            let inside = frame.minX >= sheet.minX - 0.5 && frame.maxX <= sheet.maxX + 0.5
                && frame.minY >= sheet.minY - 0.5 && frame.maxY <= sheet.maxY + 0.5
            let visible = frame.minY >= -0.5 && frame.maxY <= room + 0.5
            if !inside || !visible { problems.append("\(name): \(key) \(frame) is cut by the sheet \(sheet)") }
        }
        return problems
    }
}

/// WIN-1: the main window's size and position come back on relaunch, fitted to today's screen, and a hosted
/// test run neither saves nor restores a frame (AppKit would write it to the app's own defaults domain).
final class WindowFrameRestoreTests: XCTestCase {
    private let visible = NSRect(x: 0, y: 25, width: 1512, height: 920)
    private let minimum = WindowLayout.minimumContentSize

    func testTheTestHostNeverRestoresAFrame() {
        XCTAssertFalse(WindowChrome.restoresFrame(hostingTests: true))
        XCTAssertTrue(WindowChrome.restoresFrame(hostingTests: false))
        XCTAssertTrue(AppRuntimeEnvironment.isHostingTests, "harness: this suite runs in the test host")
    }

    func testASavedFrameInsideTheScreenIsKept() {
        let saved = NSRect(x: 100, y: 80, width: 1200, height: 800)
        XCTAssertEqual(WindowChrome.fittedFrame(saved, minimum: minimum, visible: visible), saved)
    }

    func testASavedFrameIsNeverBelowTheMinimumNorLargerThanTheScreen() {
        let small = WindowChrome.fittedFrame(NSRect(x: 10, y: 30, width: 400, height: 300), minimum: minimum, visible: visible)
        XCTAssertEqual(small.size, minimum)
        let large = WindowChrome.fittedFrame(NSRect(x: 0, y: 25, width: 2560, height: 1400), minimum: minimum, visible: visible)
        XCTAssertEqual(large.size, visible.size)
    }

    func testAFrameSavedOnARemovedDisplayIsMovedOntoTheScreen() {
        let fitted = WindowChrome.fittedFrame(NSRect(x: 2600, y: -900, width: 1180, height: 760), minimum: minimum, visible: visible)
        XCTAssertTrue(visible.contains(fitted), "\(fitted) is inside \(visible)")
        XCTAssertEqual(fitted.size, CGSize(width: 1180, height: 760))
    }
}

// AUD2-5: moved from AutomaticReconnectTests.swift; it compares the app's localized strings,
// so it runs only where the app hosts the tests (the Scheme Gate).
extension AutomaticReconnectTests {
    func testTheExhaustionTextSaysWhichLimitWasHitInEnglishAndJapanese() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        XCTAssertEqual(AppState.automaticReconnectExhaustedText(.bursts),
                       "PathChanger stopped trying to reconnect after 10 attempts. The phone may still show the last location. Press Reapply to try again, Clear to end it, or Start to reconnect.")
        XCTAssertEqual(AppState.automaticReconnectExhaustedText(.duration),
                       "PathChanger stopped trying to reconnect after 30 minutes. The phone may still show the last location. Press Reapply to try again, Clear to end it, or Start to reconnect.")
        let path = try XCTUnwrap(Bundle.main.path(forResource: "ja", ofType: "lproj"))
        let japanese = try XCTUnwrap(Bundle(path: path))
        for key in ["autoReconnect.exhausted.bursts", "autoReconnect.exhausted.duration"] {
            let text = japanese.localizedString(forKey: key, value: "MISSING", table: nil)
            XCTAssertNotEqual(text, "MISSING", key)
            XCTAssertTrue(text.contains("「Clear」"), text)
            XCTAssertTrue(text.contains("「Reapply」") && text.contains("「Start」"), text)
        }
        XCTAssertTrue(japanese.localizedString(forKey: "autoReconnect.exhausted.bursts", value: nil, table: nil).contains("10"))
        XCTAssertTrue(japanese.localizedString(forKey: "autoReconnect.exhausted.duration", value: nil, table: nil).contains("30"))
    }
}

// AUD2-5: moved from UIComponentTests.swift; most of its checks compare the app's localized
// strings, which run only where the app hosts the tests (the Scheme Gate).
/// G5 U3: the Stop latch's Move reason (C3/W1/W2), the pill's unconfirmed Stop and bounded Retry
/// (H6/W3), and Stop Reconnecting asking first (H5). English is the spec of record.
final class LatchPresentationTests: XCTestCase {
    private let stopLatchText = "Stop requested — disconnection not confirmed. Start the tunnel again before moving."
    private let stopLatchSubtitle = "Move is unavailable while the tunnel is stopped by request."

    func testTheStopLatchIsTheMoveReasonWithItsSubtitle() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let reason = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport, stopLatch: true)
        XCTAssertEqual(reason, .stopLatch)
        XCTAssertEqual(reason?.text, stopLatchText)
        XCTAssertEqual(reason?.subtitle, stopLatchSubtitle)
        XCTAssertEqual(MoveDisabledReason.select(
            canMove: false, hasDevice: false, clearBlock: .clearInProgress, canStartSimulation: false, mode: .route,
            stopLatch: true), .stopLatch, "the latch is named before any other reason")
        XCTAssertNil(MoveDisabledReason.select(
            canMove: true, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport, stopLatch: true))
        XCTAssertNil(MoveDisabledReason.selectLocation.subtitle)
    }

    // GUI finding 1: W1 only when the disconnect is genuinely unconfirmed; otherwise the neutral W1n, with W2 either way.
    func testALatchedStopWithoutAnUnconfirmedOutcomeUsesTheNeutralReason() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let neutral = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport,
            stopLatch: true, stopLatchUnconfirmed: false)
        XCTAssertEqual(neutral, .stopLatchNeutral)
        XCTAssertEqual(neutral?.text, "Tunnel stopped by request. Start the tunnel again before moving.")
        XCTAssertEqual(neutral?.subtitle, stopLatchSubtitle)
        let unconfirmed = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport,
            stopLatch: true, stopLatchUnconfirmed: true)
        XCTAssertEqual(unconfirmed, .stopLatch)
        XCTAssertEqual(unconfirmed?.text, stopLatchText)
        XCTAssertEqual(unconfirmed?.subtitle, stopLatchSubtitle)
    }

    func testTheJapaneseNeutralLatchReasonIsTheApprovedText() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let path = try XCTUnwrap(Bundle(for: AppState.self).path(forResource: "ja", ofType: "lproj"))
        let japanese = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(japanese.localizedString(forKey: "location.action.disabled.stopLatchNeutral", value: nil, table: nil),
                       "トンネルは要求により停止しています。移動する前にトンネルを再度開始してください。")
    }

    func testThePillReportsAnUnconfirmedStopAndOffersABoundedRetry() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        func pill(unconfirmed: Bool, remaining: Int) -> TunnelPillModel {
            TunnelPillModel.resolve(
                isRunning: false, requiresLocationQuitDecision: false, isWaitingForDevice: false, isStarting: false,
                isError: false, isAutoReconnecting: false, hasSelectedDevice: true,
                stopUnconfirmed: unconfirmed, retryRemaining: remaining, retryBudget: 3)
        }
        XCTAssertEqual(pill(unconfirmed: true, remaining: 2).statusText, "Stop requested — disconnection not confirmed.")
        XCTAssertTrue(pill(unconfirmed: true, remaining: 2).showsRetryDisconnect)
        XCTAssertEqual(pill(unconfirmed: true, remaining: 2).retryDisconnectTitle, "Retry disconnect (2 of 3 remaining)")
        XCTAssertEqual(pill(unconfirmed: true, remaining: 0).statusText, "Stop requested — disconnection not confirmed.",
                       "at zero the text stays")
        XCTAssertFalse(pill(unconfirmed: true, remaining: 0).showsRetryDisconnect, "at zero Retry is hidden")
        XCTAssertNil(pill(unconfirmed: true, remaining: 0).retryDisconnectTitle)
        XCTAssertEqual(pill(unconfirmed: false, remaining: 3).statusText, "Tunnel off")
        XCTAssertFalse(pill(unconfirmed: false, remaining: 3).showsRetryDisconnect)
    }

    func testStopReconnectingAsksFirstOnlyWhenItWouldEndAHeldLocation() {
        XCTAssertEqual(TunnelPillAction.resolve(
            isRunning: false, requiresLocationQuitDecision: true, isWaitingForDevice: false, isStarting: false,
            isAutoReconnecting: true), .confirmStopReconnecting)
        XCTAssertEqual(TunnelPillAction.resolve(
            isRunning: false, requiresLocationQuitDecision: false, isWaitingForDevice: false, isStarting: false,
            isAutoReconnecting: true), .stopReconnecting)
    }

    func testTheJapaneseWordingIsTheApprovedText() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let path = try XCTUnwrap(Bundle(for: AppState.self).path(forResource: "ja", ofType: "lproj"))
        let japanese = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(japanese.localizedString(forKey: "location.action.disabled.stopLatch", value: nil, table: nil),
                       "停止が要求されました — 切断は未確認です。移動する前にトンネルを再度開始してください。")
        XCTAssertEqual(japanese.localizedString(forKey: "location.action.disabled.stopLatch.subtitle", value: nil, table: nil),
                       "トンネルが要求により停止している間、移動は利用できません。")
        XCTAssertEqual(String(format: japanese.localizedString(forKey: "tunnel.retryDisconnect.remaining", value: nil, table: nil), 2, 3),
                       "切断を再試行（残り 2/3）")
    }
}

// AUD2-5: moved from ModePersistenceTests.swift; it compares the app's localized strings.
extension ModePersistenceTests {
    func testClearPublishesBusyStoppedStateWhileApplicationDrains() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let fake = FakeLocationInjector()
        let cancelled = expectation(description: "Pending joystick update cancelled")
        await fake.setApplicationCancellationObserver { cancelled.fulfill() }
        let (state, session) = makeJoystickState(injector: fake)
        let startup = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await startup.value
        await fake.waitUntilApplicationPending()
        let receipt = state.locationSessionCoordinator.state.lastAcknowledgedReceipt
        let desired = state.locationSessionCoordinator.state.desiredLocation

        let clearing = Task { await state.clearLocation() }
        await fulfillment(of: [cancelled], timeout: 1)

        XCTAssertEqual(
            state.locationPresentation.applicationLabel,
            NSLocalizedString("location.status.application.clearing", comment: "")
        )
        XCTAssertFalse(state.locationPresentation.isMovementActive)
        XCTAssertFalse(state.locationPresentation.canApply)
        XCTAssertFalse(state.locationPresentation.canMove)
        XCTAssertFalse(state.locationPresentation.canClear)
        XCTAssertFalse(state.canStartSimulation)
        XCTAssertFalse(state.isSimulating)
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .idle)
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, receipt)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, desired)
        let calls = await fake.calls()
        XCTAssertFalse(calls.contains {
            if case .clear = $0 { return true }
            return false
        })

        await fake.releaseNextApplication(session: session)
        await clearing.value
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertFalse(state.locationPresentation.canClear)
    }
}

/// AUD2-8: the onboarding card describes the managed Python runtime, not a system Python 3.9+.
final class OnboardingPythonCardTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func strings(_ language: String) throws -> [String: String] {
        try XCTUnwrap(NSDictionary(
            contentsOf: root.appendingPathComponent("PathChanger/Resources/\(language).lproj/Localizable.strings")
        ) as? [String: String], language)
    }

    func testTheCardNamesTheManagedRuntimesPython() throws {
        let view = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/OnboardingView.swift"), encoding: .utf8)
        XCTAssertFalse(view.contains("3.9"), "no system Python 3.9+ claim")
        XCTAssertFalse(view.contains("built-in Python"))
        XCTAssertTrue(view.contains("title: L10n.Onboarding.pythonTitle(ManagedLocationRuntimeContract.pythonSnapshotVersion),"))
        XCTAssertTrue(view.contains("installCommand: L10n.Onboarding.pythonDetail(ManagedLocationRuntimeContract.pythonSnapshotVersion),"))
        XCTAssertEqual(ManagedLocationRuntimeContract.pythonSnapshotVersion, "3.13")
    }

    func testBothLanguagesDescribeTheManagedRuntimeAndHowToInstallItsPython() throws {
        let english = try strings("en")
        let japanese = try strings("ja")
        let version = ManagedLocationRuntimeContract.pythonSnapshotVersion
        for (language, table) in [("en", english), ("ja", japanese)] {
            let title = try XCTUnwrap(table["onboarding.python.title"], language)
            let detail = try XCTUnwrap(table["onboarding.python.detail"], language)
            XCTAssertEqual(String(format: title, version), "Python 3.13", language)
            let filled = String(format: detail, version)
            XCTAssertTrue(filled.contains("brew install python@3.13"), language)
            XCTAssertTrue(filled.contains("pyenv install 3.13"), language)
            XCTAssertFalse(filled.contains("3.9"), language)
            XCTAssertFalse(filled.contains("%"), "every placeholder is filled (\(language))")
        }
        XCTAssertTrue(english["onboarding.python.detail"]?.hasPrefix("PathChanger builds its own Python") ?? false)
        XCTAssertNotEqual(english["onboarding.python.detail"], japanese["onboarding.python.detail"], "the Japanese detail is translated")
    }

    func testTheAppShowsTheLocalizedCardText() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Reads the app's localized strings.")
        XCTAssertEqual(L10n.Onboarding.pythonTitle("3.13"), "Python 3.13")
        XCTAssertTrue(L10n.Onboarding.pythonDetail("3.13").contains("brew install python@3.13 or pyenv install 3.13"))
    }
}

/// AUD2-9: a confirmed close reports what is known; the app did not observe the phone's location.
@MainActor
final class TunnelStoppedMessageTests: XCTestCase {
    func testTheConfirmedCloseMessageClaimsOnlyWhatIsKnown() throws {
        XCTAssertEqual(
            AppState.tunnelStoppedByClosingMessage,
            "Tunnel stopped — the simulated location was ended by closing the connection"
        )
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        XCTAssertFalse(app.contains("statusMessage = \"Tunnel stopped — the device is back on its real location\""))
        XCTAssertEqual(
            app.components(separatedBy: "statusMessage = AppState.tunnelStoppedByClosingMessage").count - 1, 2,
            "the Stop path and Retry Disconnect share the one message"
        )
    }
}

/// AUD2-10c: the route library's JSON is read and written off the main actor.
@MainActor
final class RouteLibraryOffMainStorageTests: XCTestCase {
    private var directory: URL!
    private var storageURL: URL { directory.appendingPathComponent("routes.json") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("tmp_rovodev-routelib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func route(_ name: String, points: Int = 2) -> SavedRoute {
        SavedRoute(name: name, coordinates: (0..<points).map { index in
            LocationCoordinate(latitude: 35.0 + Double(index) * 1e-5, longitude: 139.0)
        })
    }

    func testAStoredLibraryArrivesAfterInitInsteadOfBlockingIt() async throws {
        try JSONEncoder().encode([route("Stored")]).write(to: storageURL)
        let manager = RouteLibraryManager(storageURL: storageURL)
        XCTAssertFalse(manager.hasLoadedRoutes, "the file is read off the main actor")
        XCTAssertTrue(manager.routes.isEmpty)
        await manager.waitUntilStored()
        XCTAssertTrue(manager.hasLoadedRoutes)
        XCTAssertEqual(manager.routes.map(\.name), ["Stored"])
    }

    func testWithoutAStoredLibraryTheManagerIsLoadedAtOnce() {
        let manager = RouteLibraryManager(storageURL: storageURL)
        XCTAssertTrue(manager.hasLoadedRoutes)
    }

    func testARouteAddedWhileTheLibraryLoadsIsKeptAndNeverReplacesTheStoredOnes() async throws {
        try JSONEncoder().encode([route("Stored")]).write(to: storageURL)
        let manager = RouteLibraryManager(storageURL: storageURL)
        manager.addRoute(route("Added early"))
        await manager.waitUntilStored()
        XCTAssertEqual(manager.routes.map(\.name), ["Stored", "Added early"])
        let reloaded = RouteLibraryManager(storageURL: storageURL)
        await reloaded.waitUntilStored()
        XCTAssertEqual(reloaded.routes.map(\.name), ["Stored", "Added early"], "the early change was saved after the load")
    }

    func testSavesLandInOrderAndTheLastChangeWins() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let first = route("First")
        manager.addRoute(first)
        manager.addRoute(route("Second"))
        manager.deleteRoute(first)
        manager.addRoute(route("Third"))
        await manager.waitUntilStored()
        let reloaded = RouteLibraryManager(storageURL: storageURL)
        await reloaded.waitUntilStored()
        XCTAssertEqual(reloaded.routes.map(\.name), ["Second", "Third"])
    }

    func testALargeLibraryKeepsLoadAndSaveOffTheMainActor() async throws {
        // 50 routes of 2000 points (4 MB): 83 ms to load and 106 ms to save on the main actor before AUD2-10c.
        try JSONEncoder().encode((0..<50).map { route("Route \($0)", points: 2_000) }).write(to: storageURL)
        var start = CFAbsoluteTimeGetCurrent()
        let manager = RouteLibraryManager(storageURL: storageURL)
        let initMilliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000
        await manager.waitUntilStored()
        XCTAssertEqual(manager.routes.count, 50)
        start = CFAbsoluteTimeGetCurrent()
        manager.addRoute(route("One more"))
        let saveMilliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000
        await manager.waitUntilStored()
        XCTAssertLessThan(initMilliseconds, 50, "init must not decode the library on the main actor")
        XCTAssertLessThan(saveMilliseconds, 50, "a change must not encode the library on the main actor")
        let reloaded = RouteLibraryManager(storageURL: storageURL)
        await reloaded.waitUntilStored()
        XCTAssertEqual(reloaded.routes.count, 51)
    }
}

/// UI-008: VoiceOver names for Saved & History, the one-row panel, the map's stops and onboarding.
@MainActor
final class UIAccessibilityLabelTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let keys = [
        "accessibility.search", "search.placeholder", "accessibility.location.status", "accessibility.saved.close",
        "accessibility.saved.select.hint", "accessibility.saved.remove.favorites", "accessibility.saved.remove.places",
        "accessibility.saved.remove.recent", "accessibility.saved.clear.favorites", "accessibility.saved.clear.places",
        "accessibility.saved.clear.recent", "accessibility.map.stop", "accessibility.map.removeStop",
        "accessibility.onboarding.progress", "onboarding.dependency.installed", "onboarding.dependency.notInstalled",
        "onboarding.dependency.versionTooOld"
    ]

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func strings(_ language: String) throws -> [String: String] {
        try XCTUnwrap(NSDictionary(
            contentsOf: root.appendingPathComponent("PathChanger/Resources/\(language).lproj/Localizable.strings")
        ) as? [String: String], language)
    }

    private func placeholders(_ text: String) -> [String] {
        let regex = try? NSRegularExpression(pattern: "%(\\d+\\$)?[@d]")
        let range = NSRange(text.startIndex..., in: text)
        return (regex?.matches(in: text, range: range) ?? []).compactMap { Range($0.range, in: text).map { String(text[$0]) } }.sorted()
    }

    func testEveryNewVoiceOverStringIsTranslated() throws {
        let english = try strings("en")
        let japanese = try strings("ja")
        for key in keys {
            let englishText = try XCTUnwrap(english[key], "en \(key)")
            let japaneseText = try XCTUnwrap(japanese[key], "ja \(key)")
            XCTAssertNotEqual(englishText, japaneseText, "\(key) is translated")
            XCTAssertEqual(placeholders(englishText), placeholders(japaneseText), "\(key) keeps its placeholders")
        }
        XCTAssertEqual(english["accessibility.saved.remove.favorites"], "Remove %@ from Favorites")
        XCTAssertEqual(japanese["accessibility.saved.remove.recent"], "%@を履歴から削除")
        XCTAssertEqual(english["accessibility.onboarding.progress"], "Step %1$d of %2$d")
    }

    func testSavedAndHistoryNamesWhatEachButtonDoes() throws {
        let card = try source("PathChanger/UI/SavedPlacesCard.swift")
        for expected in [
            ".accessibilityLabel(L10n.Accessibility.savedRemove(item.name, tab: tab))",
            ".accessibilityLabel(L10n.Accessibility.savedClose)",
            ".accessibilityLabel(L10n.Accessibility.savedClear(tab))",
            ".accessibilityAddTraits(tab == item ? .isSelected : [])",
            ".accessibilityAddTraits(.isHeader)",
            ".accessibilityValue(item.coordinate.formattedShort)",
            ".accessibilityHint(L10n.Accessibility.savedSelectHint)"
        ] {
            XCTAssertTrue(card.contains(expected), expected)
        }
        XCTAssertEqual(SavedTab.allCases.map(\.accessibilityKey), ["favorites", "places", "recent"])
    }

    func testTheOneRowPanelAndTheMapReadInOrder() throws {
        let design = try source("PathChanger/UI/DesignSystem.swift")
        let content = try source("PathChanger/UI/ContentView.swift")
        let map = try source("PathChanger/UI/SimulationView.swift")
        XCTAssertTrue(design.contains(".accessibilityLabel(L10n.Accessibility.search)"), "collapsed search button")
        XCTAssertTrue(content.contains(".accessibilityLabel(L10n.Accessibility.search)"), "search field")
        XCTAssertFalse(design.contains("\"Search for a place\"") || content.contains("\"Search for a place\""), "no English-only label")
        XCTAssertTrue(design.contains(".accessibilityAddTraits(.isStaticText)"), "status fields are static text")
        XCTAssertTrue(design.contains(".accessibilityLabel(L10n.Accessibility.locationStatus)"), "status group")
        XCTAssertTrue(content.contains("mapChrome\n                        .accessibilitySortPriority(1)"), "panel before map")
        XCTAssertTrue(map.contains(".clipped()\n                // UI-008: the map controls come before the map's stops and places.\n"
            + "                .accessibilitySortPriority(-1)"), "controls before the map")
        XCTAssertTrue(map.contains(".accessibilityLabel(L10n.Accessibility.map)"), "the map is a named container")
        XCTAssertTrue(map.contains(".accessibilityLabel(L10n.Accessibility.mapStop(index + 1))"))
        XCTAssertTrue(map.contains(".accessibilityAction(named: Text(L10n.Accessibility.mapRemoveStop)) {\n"
            + "                                    onRemoveStop(index)"), "a stop can be removed without a double click")
    }

    func testOnboardingReadsItsStepAndEachDependencysState() throws {
        let view = try source("PathChanger/UI/OnboardingView.swift")
        XCTAssertTrue(view.contains("L10n.Accessibility.onboardingProgress(step: viewModel.currentStep.rawValue + 1,"))
        XCTAssertTrue(view.contains(".accessibilityValue(statusText)"), "the dependency card reads its state")
        XCTAssertTrue(view.contains(".recordsMapOverlayFrame(\"onboarding.headerIcon\")\n                .accessibilityHidden(true)"))
        XCTAssertFalse(view.contains("\"Version too old\"") || view.contains("\"Not installed\""), "the state text is localized")
        XCTAssertGreaterThanOrEqual(view.components(separatedBy: ".accessibilityElement(children: .combine)").count - 1, 3,
                                    "feature rows, setup steps and dependency cards read as one element each")
    }

    func testTheAppFormatsTheVoiceOverNames() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Reads the app's localized strings.")
        XCTAssertEqual(L10n.Accessibility.savedRemove("Home", tab: .favorites), "Remove Home from Favorites")
        XCTAssertEqual(L10n.Accessibility.savedRemove("Home", tab: .recent), "Remove Home from Recents")
        XCTAssertEqual(L10n.Accessibility.savedClear(.places), "Clear all Places")
        XCTAssertEqual(L10n.Accessibility.mapStop(3), "Stop 3")
        XCTAssertEqual(L10n.Accessibility.onboardingProgress(step: 2, of: 4), "Step 2 of 4")
        XCTAssertEqual(L10n.Accessibility.search, "Search for a place")
    }
}

/// Q6 D4: a connection loss marks the location Uncertain only when it is genuinely unknown.
@MainActor
final class LocationLossEvidenceTests: XCTestCase {
    private let spot = LocationCoordinate(latitude: 35.0, longitude: 139.0)

    private func readyCoordinator() -> LocationSessionCoordinator {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        coordinator.connectionReady(LocationSessionIdentity(stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1))
        return coordinator
    }

    private func isUncertain(_ coordinator: LocationSessionCoordinator) -> Bool {
        if case .uncertain = coordinator.state.application { return true }
        return false
    }

    func testALossWithNothingAppliedKeepsTheLocationIdle() {
        let coordinator = readyCoordinator()
        coordinator.connectionLost(reason: "Device disconnected")
        XCTAssertEqual(coordinator.state.application, .idle)
        if case .ready = coordinator.state.connection { XCTFail("the connection still reads Ready after a loss") }
    }

    func testALossAfterOnlySelectingASpotKeepsTheLocationIdle() {
        let coordinator = readyCoordinator()
        coordinator.select(spot, mode: .teleport)
        coordinator.connectionLost(reason: "Device disconnected")
        XCTAssertEqual(coordinator.state.application, .idle, "nothing was sent, so nothing can be held")
    }

    func testALossWhileApplyingIsUncertain() throws {
        let coordinator = readyCoordinator()
        coordinator.select(spot, mode: .teleport)
        _ = try coordinator.beginApplication()
        coordinator.connectionLost(reason: "Device disconnected")
        XCTAssertTrue(isUncertain(coordinator), "a request in flight may have reached the phone")
    }

    func testALossAfterAnUnconfirmedClearStaysUncertain() {
        let coordinator = readyCoordinator()
        coordinator.commitClearWithoutHeldSession(reason: "No held session")
        let before = isUncertain(coordinator)
        coordinator.connectionLost(reason: "Device disconnected")
        XCTAssertEqual(isUncertain(coordinator), before)
    }
}

/// Q6 D5: every `L10n.text` English text equals its `en` entry and has a Japanese one, the two
/// tables carry the same keys, and no key is unused.
final class LocalizationCoverageTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func table(_ language: String) throws -> [String: String] {
        let url = root.appendingPathComponent("PathChanger/Resources/\(language).lproj/Localizable.strings")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }

    private func source() throws -> String {
        let base = root.appendingPathComponent("PathChanger")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        var text = ""
        for case let url as URL in files where url.pathExtension == "swift" {
            text += try String(contentsOf: url, encoding: .utf8) + "\n"
        }
        return text
    }

    private func matches(_ pattern: String, in text: String) throws -> [[String]] {
        let regex = try NSRegularExpression(pattern: pattern)
        let nsText = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).map { match in
            (0..<match.numberOfRanges).map { nsText.substring(with: match.range(at: $0)) }
        }
    }

    private func formatCount(_ text: String) -> Int { text.components(separatedBy: "%@").count - 1 }

    func testEveryInlineEnglishTextMatchesTheTablesInBothLanguages() throws {
        let english = try table("en"), japanese = try table("ja"), code = try source()
        let calls = try matches(#"L10n\.text\(\s*"([^"]+)",\s*((?:"(?:[^"\\]|\\.)*"\s*\+?\s*)+)\)"#, in: code)
        XCTAssertGreaterThanOrEqual(calls.count, 70, "the scan found too few L10n.text calls")
        for call in calls {
            let key = call[1]
            let inline = try matches(#""((?:[^"\\]|\\.)*)""#, in: call[2]).map { $0[1] }.joined()
            XCTAssertEqual(english[key], inline, "en for \(key) differs from the English at its call site")
            let translated = try XCTUnwrap(japanese[key], "no Japanese for \(key)")
            XCTAssertFalse(translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "ja for \(key) is empty")
            XCTAssertNotEqual(translated, inline, "ja for \(key) is untranslated")
            XCTAssertEqual(formatCount(translated), formatCount(inline), "ja for \(key) has different arguments")
        }
    }

    func testBothTablesCarryTheSameKeysAndEveryKeyIsUsed() throws {
        let english = try table("en"), japanese = try table("ja"), code = try source()
        XCTAssertEqual(Set(english.keys), Set(japanese.keys))
        XCTAssertEqual(english.filter { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.key).sorted(), [], "empty en localization values")
        XCTAssertEqual(japanese.filter { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.key).sorted(), [], "empty ja localization values")
        let unused = english.keys.filter { !code.contains("\"\($0)\"") }.sorted()
        XCTAssertEqual(unused, [], "unused localization keys")
    }

    func testAMissingKeyFallsBackToItsEnglish() {
        XCTAssertEqual(L10n.text("q6.test.missingKey", "Fallback English"), "Fallback English")
    }

    /// BL-036: OnboardingView, ContentView coach/reapply/clear UI (including disabled reasons
    /// and the Clear confirmation dialog), and OrganicChrome's reconnect tooltip and stop-tunnel
    /// confirmation dialog must route all user-facing copy through `L10n.text` with matching
    /// `en`/`ja` catalog entries and honest stop-dialog wording.
    func testOnboardingCoachAndTunnelDialogStringsAreLocalized() throws {
        let onboarding = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/OnboardingView.swift"), encoding: .utf8)
        let rawUIControlPattern = #"(?:\b(?:Button|Text|Label|ProgressView)|\.(?:help|accessibilityLabel|accessibilityHint|confirmationDialog))\(\s*"([^"]+)""#
        let rawOnboardingLiterals = try matches(rawUIControlPattern, in: onboarding)
            .map { $0[1] }
            .filter { $0 != #"\(number)"# }
        XCTAssertEqual(rawOnboardingLiterals, [], "OnboardingView hardcodes raw UI literals: \(rawOnboardingLiterals)")
        let onboardingKeys = [
            "onboarding.welcome.title", "onboarding.step.dependencies", "onboarding.step.deviceSetup", "onboarding.step.complete",
            "onboarding.back", "onboarding.getStarted", "onboarding.continueAnyway", "onboarding.next", "onboarding.welcome.tagline",
            "onboarding.dependencies.checking", "onboarding.dependencies.allInstalled", "onboarding.dependencies.someMissing",
            "onboarding.dependencies.recheck", "onboarding.dependencies.clickNext", "onboarding.dependency.installButton",
            "onboarding.deviceSetup.heading", "onboarding.complete.heading", "onboarding.copied"
        ]
        for key in onboardingKeys {
            XCTAssertTrue(onboarding.contains("L10n.text(\"\(key)\","), "OnboardingView missing L10n.text call for \(key)")
        }

        let content = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        let reapplyEnumStart = try XCTUnwrap(content.range(of: "enum LocationReapplyAvailability: Equatable {"))
        let reapplyEnumEnd = try XCTUnwrap(content.range(of: "static func resolve(", range: reapplyEnumStart.upperBound..<content.endIndex))
        let reapplyReasonsSection = String(content[reapplyEnumStart.lowerBound..<reapplyEnumEnd.lowerBound])
        let reapplyReasonKeys = [
            "location.reapply.reason.tunnelNotLive", "location.reapply.reason.nothingHeld", "location.reapply.reason.clearing",
            "location.reapply.reason.clearUnresolved", "location.reapply.reason.reapplying"
        ]
        for key in reapplyReasonKeys {
            XCTAssertTrue(reapplyReasonsSection.contains("L10n.text(\"\(key)\","), "LocationReapplyAvailability missing L10n.text for \(key)")
        }

        let clearDialogStart = try XCTUnwrap(content.range(of: "isClearConfirmationShown"))
        let clearDialogAnchor = content.index(clearDialogStart.lowerBound, offsetBy: -120, limitedBy: content.startIndex) ?? content.startIndex
        let clearDialogEnd = try XCTUnwrap(content.range(of: "private var locationRowMeasurements:", range: clearDialogStart.upperBound..<content.endIndex))
        let clearDialogSection = String(content[clearDialogAnchor..<clearDialogEnd.lowerBound])
        let rawClearDialogLiterals = try matches(rawUIControlPattern, in: clearDialogSection)
            .map { $0[1] }.filter { $0 != "Location" }
        XCTAssertEqual(rawClearDialogLiterals, [], "Clear confirmation dialog hardcodes raw English literals: \(rawClearDialogLiterals)")
        for key in ["location.clearDialog.title", "location.action.clear", "action.cancel", "location.clearDialog.message"] {
            XCTAssertTrue(clearDialogSection.contains("L10n.text(\"\(key)\","), "Clear confirmation dialog missing L10n.text for \(key)")
        }

        let coachStart = try XCTUnwrap(content.range(of: "private var coachToast: some View {"))
        let coachEnd = try XCTUnwrap(content.range(of: "private func updateCoach()", range: coachStart.upperBound..<content.endIndex))
        let coachSection = String(content[coachStart.lowerBound..<coachEnd.lowerBound])
        XCTAssertEqual(try matches(rawUIControlPattern, in: coachSection).map { $0[1] }, [], "coachToast hardcodes raw English strings")
        let coachKeys = ["location.coach.ready", "location.coach.connectFirst", "location.coach.dismiss"]
        for key in coachKeys {
            XCTAssertTrue(coachSection.contains("L10n.text(\"\(key)\","), "coachToast missing L10n.text call for \(key)")
        }

        let reapplyBtnStart = try XCTUnwrap(content.range(of: "private func reapplyLocationButton("))
        let clearBtnEnd = try XCTUnwrap(content.range(of: "private func connectionTone(", range: reapplyBtnStart.upperBound..<content.endIndex))
        let reapplyAndClearSection = String(content[reapplyBtnStart.lowerBound..<clearBtnEnd.lowerBound])
        let rawActionLiterals = try matches(rawUIControlPattern, in: reapplyAndClearSection).map { $0[1] }
        XCTAssertEqual(rawActionLiterals, [], "Reapply and Clear controls hardcode raw English strings: \(rawActionLiterals)")
        let actionKeys = [
            "location.reapply.title", "location.reapply.help", "location.reapply.hint",
            "action.clear", "location.clear.help", "location.clear.disabledHelp", "location.clear.hint"
        ]
        for key in actionKeys {
            XCTAssertTrue(reapplyAndClearSection.contains("L10n.text(\"\(key)\","), "Reapply/Clear section missing L10n.text call for \(key)")
        }

        let chrome = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/OrganicChrome.swift"), encoding: .utf8)
        let tunnelStart = try XCTUnwrap(chrome.range(of: "private var tunnelButton: some View {"))
        let tunnelEnd = try XCTUnwrap(chrome.range(of: "private func chromeIconButton(", range: tunnelStart.upperBound..<chrome.endIndex))
        let tunnelSection = String(chrome[tunnelStart.lowerBound..<tunnelEnd.lowerBound])
        XCTAssertEqual(try matches(rawUIControlPattern, in: tunnelSection).map { $0[1] }, [], "OrganicChrome.tunnelButton hardcodes raw English strings")
        for key in ["tunnel.pill.helpReconnecting", "tunnel.stopDialog.title", "tunnel.stopDialog.confirm", "tunnel.stopDialog.message", "action.cancel"] {
            XCTAssertTrue(tunnelSection.contains("L10n.text(\"\(key)\","), "OrganicChrome.tunnelButton missing L10n.text call for \(key)")
        }

        let english = try table("en"), japanese = try table("ja")
        let clearDisabledEn = try XCTUnwrap(english["location.clear.disabledHelp"], "missing en location.clear.disabledHelp")
        let clearDisabledJa = try XCTUnwrap(japanese["location.clear.disabledHelp"], "missing ja location.clear.disabledHelp")
        XCTAssertFalse(clearDisabledEn.contains("no simulated location is held"), "location.clear.disabledHelp must stay state-neutral (Clear is also disabled while clearing or disconnected)")
        XCTAssertFalse(clearDisabledJa.contains("保持されていません"), "ja location.clear.disabledHelp must stay state-neutral")
        for stopKey in ["tunnel.stopDialog.message", "settingsPanel.tunnel.stopConfirm.message"] {
            let enMessage = try XCTUnwrap(english[stopKey], "missing en entry for \(stopKey)")
            let jaMessage = try XCTUnwrap(japanese[stopKey], "missing ja entry for \(stopKey)")
            XCTAssertFalse(enMessage.contains("Stopping it ends the location"), "\(stopKey) must not promise Stop unconditionally ends device location")
            XCTAssertTrue(enMessage.contains("confirm") && enMessage.contains("may remain held"), "\(stopKey) must note unconfirmed disconnect may keep location held")
            XCTAssertFalse(jaMessage.contains("停止するとデバイス上の位置情報も終了します") || jaMessage.contains("停止すると、デバイス上の位置は終了します"), "ja \(stopKey) must not promise Stop ends location")
            XCTAssertTrue(jaMessage.contains("確認できない") && jaMessage.contains("保持されたまま"), "ja \(stopKey) must note unconfirmed disconnect may keep location held")
        }
        let requiredJapaneseKeys = reapplyReasonKeys + coachKeys + [
            "onboarding.step.dependencies", "onboarding.continueAnyway", "onboarding.dependency.installButton",
            "location.reapply.title", "location.clear.help", "location.clear.disabledHelp", "location.clear.hint",
            "location.clearDialog.title", "location.clearDialog.message", "tunnel.pill.helpReconnecting", "tunnel.stopDialog.title", "tunnel.stopDialog.message"
        ]
        for key in requiredJapaneseKeys {
            let jaValue = try XCTUnwrap(japanese[key], "missing ja entry for \(key)")
            XCTAssertFalse(jaValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty ja entry for \(key)")
        }
    }
}

/// Q6 D6: an unconfirmed disconnect says whether a close was sent; only a confirmed close ends the location.
@MainActor
final class StopDisconnectMessageTests: XCTestCase {
    func testEachUnconfirmedOutcomeNamesWhetherTheCloseWasSent() {
        XCTAssertEqual(AppState.tunnelStopUnconfirmedMessage(.failed(["a"])), AppState.tunnelStopCloseSentMessage)
        XCTAssertEqual(AppState.tunnelStopUnconfirmedMessage(.notAsked(["a"])), AppState.tunnelStopCloseNotSentMessage)
        XCTAssertEqual(AppState.tunnelStopUnconfirmedMessage(.unidentified), AppState.tunnelStopCloseNotSentMessage)
        XCTAssertNil(AppState.tunnelStopUnconfirmedMessage(.pending(["a"])))
        XCTAssertNil(AppState.tunnelStopUnconfirmedMessage(.confirmed(["a"])))
        XCTAssertNil(AppState.tunnelStopUnconfirmedMessage(.nothingHeld))
        XCTAssertNotEqual(AppState.tunnelStopCloseSentMessage, AppState.tunnelStopCloseNotSentMessage)
        XCTAssertNotEqual(AppState.tunnelStopCloseSentMessage, AppState.tunnelStoppedByClosingMessage)
    }
}
