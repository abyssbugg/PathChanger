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

    func testEveryPageKeepsItsIconAndButtonsInsideTheSheet() async {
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
