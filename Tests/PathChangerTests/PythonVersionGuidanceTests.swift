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
