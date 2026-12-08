//
//  PythonVersionGuidanceTests.swift
//  PathChangerTests
//
//  P1-2b (owner, 2026-12-01): the managed runtime needs Python 3.13. When no 3.13 is
//  found, or an existing runtime runs another version, the message says exactly what
//  to do: install Python 3.13 with Homebrew or pyenv, then press Install pymobiledevice3.
//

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
