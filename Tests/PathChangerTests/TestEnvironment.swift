//
//  TestEnvironment.swift
//  PathChangerTests
//
//  Shared test-environment helpers.
//

import XCTest
@testable import PathChanger

enum PathChangerTestEnvironment {
    static var isCI: Bool {
        ProcessInfo.processInfo.environment["CI"] == "true"
    }

    static var runsDeviceIntegrationTests: Bool {
        runsDeviceIntegrationTests(environment: ProcessInfo.processInfo.environment)
    }

    static func runsDeviceIntegrationTests(environment: [String: String]) -> Bool {
        environment["PATHCHANGER_RUN_DEVICE_TESTS"] == "1"
    }

    static func skipDeviceIntegrationTestsUnlessEnabled(
        _ reason: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        if !runsDeviceIntegrationTests(environment: environment) {
            throw XCTSkip("""
            Skipping device/privileged integration test. \(reason)
            Set PATHCHANGER_RUN_DEVICE_TESTS=1 on a prepared macOS host with device access to enable it.
            """)
        }
    }

    // MARK: - Managed Python runtime (F-18)

    /// Whether tests that exec the managed Python runtime (or the real bridge
    /// script) may run. Opt-in only: the default suite must pass on a host without
    /// the runtime installed, using synthetic fixtures and fake processes instead.
    static var runsManagedRuntimeTests: Bool {
        runsManagedRuntimeTests(environment: ProcessInfo.processInfo.environment)
    }

    static func runsManagedRuntimeTests(environment: [String: String]) -> Bool {
        environment["PATHCHANGER_MANAGED_RUNTIME_PRESENT"] == "1"
    }

    /// Skip unless the managed-runtime opt-in is set AND the runtime binary exists.
    /// Never silently passes or fails when a prerequisite is absent.
    static func skipUnlessManagedRuntimeTestsEnabled(
        _ reason: String = "Executes the managed Python runtime or the real bridge script.",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard runsManagedRuntimeTests(environment: environment) else {
            throw XCTSkip("""
            Skipping managed-runtime test. \(reason)
            Set PATHCHANGER_MANAGED_RUNTIME_PRESENT=1 on a host with the managed runtime installed to enable it.
            """)
        }
        guard FileManager.default.isExecutableFile(atPath: PythonPathResolver.managedPythonPath) else {
            throw XCTSkip("Managed Python runtime is unavailable at \(PythonPathResolver.managedPythonPath)")
        }
    }

    // MARK: - Privileged tests (F-18)

    /// Whether tests needing admin/privilege may run. Opt-in only.
    static var runsPrivilegedTests: Bool {
        runsPrivilegedTests(environment: ProcessInfo.processInfo.environment)
    }

    static func runsPrivilegedTests(environment: [String: String]) -> Bool {
        environment["PATHCHANGER_RUN_PRIVILEGED_TESTS"] == "1"
    }

    static func skipUnlessPrivilegedTestsEnabled(
        _ reason: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        if !runsPrivilegedTests(environment: environment) {
            throw XCTSkip("""
            Skipping privileged test. \(reason)
            Set PATHCHANGER_RUN_PRIVILEGED_TESTS=1 on a host with the required privilege to enable it.
            """)
        }
    }
}

final class PathChangerTestEnvironmentTests: XCTestCase {
    func testDeviceIntegrationRequiresExactOptIn() {
        XCTAssertFalse(PathChangerTestEnvironment.runsDeviceIntegrationTests(environment: [:]))
        XCTAssertFalse(PathChangerTestEnvironment.runsDeviceIntegrationTests(environment: [
            "PATHCHANGER_RUN_DEVICE_TESTS": "true",
        ]))
        XCTAssertTrue(PathChangerTestEnvironment.runsDeviceIntegrationTests(environment: [
            "PATHCHANGER_RUN_DEVICE_TESTS": "1",
        ]))
    }

    func testDeviceIntegrationSkipsByDefaultOnLocalHosts() {
        XCTAssertThrowsError(
            try PathChangerTestEnvironment.skipDeviceIntegrationTestsUnlessEnabled(
                "Requires device access.",
                environment: [:]
            )
        ) { error in
            XCTAssertTrue(error is XCTSkip)
        }
    }

    func testDeviceIntegrationRunsWhenExplicitlyEnabled() {
        XCTAssertNoThrow(
            try PathChangerTestEnvironment.skipDeviceIntegrationTestsUnlessEnabled(
                "Requires device access.",
                environment: ["PATHCHANGER_RUN_DEVICE_TESTS": "1"]
            )
        )
    }

    func testManagedRuntimeRequiresExactOptIn() {
        XCTAssertFalse(PathChangerTestEnvironment.runsManagedRuntimeTests(environment: [:]))
        XCTAssertFalse(PathChangerTestEnvironment.runsManagedRuntimeTests(environment: [
            "PATHCHANGER_MANAGED_RUNTIME_PRESENT": "true",
        ]))
        XCTAssertTrue(PathChangerTestEnvironment.runsManagedRuntimeTests(environment: [
            "PATHCHANGER_MANAGED_RUNTIME_PRESENT": "1",
        ]))
    }

    func testManagedRuntimeSkipsByDefault() {
        XCTAssertThrowsError(
            try PathChangerTestEnvironment.skipUnlessManagedRuntimeTestsEnabled(
                "Requires the managed runtime.",
                environment: [:]
            )
        ) { error in
            XCTAssertTrue(error is XCTSkip)
        }
    }

    func testPrivilegedRequiresExactOptIn() {
        XCTAssertFalse(PathChangerTestEnvironment.runsPrivilegedTests(environment: [:]))
        XCTAssertTrue(PathChangerTestEnvironment.runsPrivilegedTests(environment: [
            "PATHCHANGER_RUN_PRIVILEGED_TESTS": "1",
        ]))
        XCTAssertThrowsError(
            try PathChangerTestEnvironment.skipUnlessPrivilegedTestsEnabled(
                "Requires privilege.",
                environment: [:]
            )
        ) { error in
            XCTAssertTrue(error is XCTSkip)
        }
    }
}
