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

    // MARK: - App host (AUD2-5)

    /// The bundle identifier of the PathChanger app, which hosts the tests in the
    /// Scheme Gate (the Xcode scheme's test action).
    static let appBundleIdentifier = "com.pathchanger.app"

    /// The processes that run the tests under plain `swift test`, where `Bundle.main`
    /// is the test tool rather than the app.
    static let swiftPMTestProcessNames: Set<String> = ["xctest", "swiftpm-testing-helper"]

    /// Whether the PathChanger app hosts the tests, so its bundle, resources and
    /// localizations are `Bundle.main`'s.
    static func isAppHosted(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        bundleIdentifier == appBundleIdentifier
    }

    /// Skip a test that checks the built app's bundle unless the app hosts the tests.
    /// Such tests still run in the Scheme Gate.
    static func skipUnlessAppHosted(
        _ reason: String,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) throws {
        guard isAppHosted(bundleIdentifier: bundleIdentifier) else {
            throw XCTSkip("""
            Skipping app-hosted test. \(reason)
            It runs in the Scheme Gate, where the PathChanger app hosts the tests (this host: \(bundleIdentifier ?? "no bundle identifier")).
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

    func testAppHostedRequiresThePathChangerBundle() {
        XCTAssertTrue(PathChangerTestEnvironment.isAppHosted(bundleIdentifier: "com.pathchanger.app"))
        XCTAssertFalse(PathChangerTestEnvironment.isAppHosted(bundleIdentifier: "com.apple.dt.xctest.tool"))
        XCTAssertFalse(PathChangerTestEnvironment.isAppHosted(bundleIdentifier: nil))
        XCTAssertThrowsError(
            try PathChangerTestEnvironment.skipUnlessAppHosted("Reads the app bundle.", bundleIdentifier: nil)
        ) { error in
            XCTAssertTrue(error is XCTSkip)
        }
        XCTAssertNoThrow(
            try PathChangerTestEnvironment.skipUnlessAppHosted(
                "Reads the app bundle.",
                bundleIdentifier: "com.pathchanger.app"
            )
        )
    }

    /// The app-hosted skip must never hide the Scheme Gate's checks: a host that is not
    /// the app has to be the SwiftPM test process, and nothing else.
    func testTheTestsRunInTheAppOrUnderSwiftPM() {
        let process = ProcessInfo.processInfo.processName
        XCTAssertTrue(
            PathChangerTestEnvironment.isAppHosted() ||
                PathChangerTestEnvironment.swiftPMTestProcessNames.contains(process),
            "unexpected test host \(process) (\(Bundle.main.bundleIdentifier ?? "no bundle identifier"))"
        )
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

/// A subprocess a test waits for must not hang the suite (OI-THREADS follow-up, 2026-12-10). Create it next to
/// `run()`: if the process is still running after `seconds`, it is sent SIGTERM and, 2 s later, SIGKILL, so a
/// blocked `readDataToEndOfFile()` or `waitUntilExit()` returns; `finish()` then fails the test. It runs on its
/// own thread, not a dispatch queue, because a full global thread pool is one way a test hangs. A grandchild
/// that inherited the pipe can still hold a read open; only the launched process is signalled.
final class TestProcessWatchdog: @unchecked Sendable {
    static let defaultSeconds: TimeInterval = 120

    let label: String
    let seconds: TimeInterval
    private let condition = NSCondition()
    private var finished = false
    private var stopped = false

    init(_ process: Process, seconds: TimeInterval = TestProcessWatchdog.defaultSeconds, label: String) {
        self.label = label
        self.seconds = seconds
        let watched = WatchedProcess(process: process)
        let deadline = Date().addingTimeInterval(seconds)
        let thread = Thread { [self] in
            guard waitUntilFinished(orDeadline: deadline) == false, watched.process.isRunning else { return }
            let pid = watched.process.processIdentifier
            guard pid > 1 else { return }
            condition.lock()
            stopped = true
            condition.unlock()
            kill(pid, SIGTERM)
            let killDeadline = Date().addingTimeInterval(2)
            while watched.process.isRunning, Date() < killDeadline { usleep(20_000) }
            if watched.process.isRunning { kill(pid, SIGKILL) }
        }
        thread.name = "TestProcessWatchdog: \(label)"
        thread.start()
    }

    /// True when `finish()` came first, false when the deadline passed.
    private func waitUntilFinished(orDeadline deadline: Date) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !finished, Date() < deadline { _ = condition.wait(until: deadline) }
        return finished
    }

    private struct WatchedProcess: @unchecked Sendable {
        let process: Process
    }

    /// Whether the watchdog had to stop the process.
    var didStop: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    /// Ends the watch; fails the test if the process had to be stopped.
    func finish(file: StaticString = #filePath, line: UInt = #line) {
        condition.lock()
        finished = true
        condition.signal()
        let wasStopped = stopped
        condition.unlock()
        if wasStopped {
            XCTFail("\(label): the process was still running after \(seconds) s and was stopped", file: file, line: line)
        }
    }
}

extension TestProcessWatchdog {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var watchdogs: [ObjectIdentifier: TestProcessWatchdog] = [:]
    }
    private static let registry = Registry()

    /// Runs `process` under a watchdog; wait for it with `waitUntilExit(_:)`. One line for `try process.run()`.
    static func run(_ process: Process, seconds: TimeInterval = defaultSeconds, label: String) throws {
        let watchdog = TestProcessWatchdog(process, seconds: seconds, label: label)
        do {
            try process.run()
        } catch {
            watchdog.finish()
            throw error
        }
        registry.lock.lock()
        registry.watchdogs[ObjectIdentifier(process)] = watchdog
        registry.lock.unlock()
    }

    /// Waits for `process` and fails the test if its watchdog had to stop it. A process started elsewhere gets a
    /// watch from now when `label` is given. One line for `process.waitUntilExit()`.
    static func waitUntilExit(_ process: Process, label: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        registry.lock.lock()
        var watchdog = registry.watchdogs[ObjectIdentifier(process)]
        registry.lock.unlock()
        if watchdog == nil, let label {
            watchdog = TestProcessWatchdog(process, label: label)
        }
        process.waitUntilExit()
        registry.lock.lock()
        registry.watchdogs[ObjectIdentifier(process)] = nil
        registry.lock.unlock()
        watchdog?.finish(file: file, line: line)
    }
}

final class TestProcessWatchdogTests: XCTestCase {
    func testRunAndWaitReportAProcessStillRunningAtTheLimit() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        let started = Date()
        try TestProcessWatchdog.run(process, seconds: 0.3, label: "sleep 20")
        XCTExpectFailure("the stopped process fails the test") {
            TestProcessWatchdog.waitUntilExit(process)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }

    func testRunAndWaitLeaveAProcessThatExitsInTimeAlone() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try TestProcessWatchdog.run(process, label: "true")
        TestProcessWatchdog.waitUntilExit(process)
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testAProcessStillRunningAtTheLimitIsStoppedSoItsPipeReadReturns() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let started = Date()
        let watchdog = TestProcessWatchdog(process, seconds: 0.5, label: "sleep 20")
        try process.run()
        _ = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        process.waitUntilExit()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the read and the wait return soon after the limit")
        XCTAssertTrue(watchdog.didStop)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }

    func testAProcessThatIgnoresSIGTERMIsKilled() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(20)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let started = Date()
        let watchdog = TestProcessWatchdog(process, seconds: 0.5, label: "ignores SIGTERM")
        try process.run()
        process.waitUntilExit()
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "SIGKILL follows 2 s after SIGTERM")
        XCTAssertTrue(watchdog.didStop)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    func testFinishFailsTheTestWhenTheProcessHadToBeStopped() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        let watchdog = TestProcessWatchdog(process, seconds: 0.3, label: "sleep 20")
        try process.run()
        process.waitUntilExit()
        XCTExpectFailure("finish() reports the stopped process") {
            watchdog.finish()
        }
    }

    func testAProcessThatExitsInTimeIsLeftAlone() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let watchdog = TestProcessWatchdog(process, seconds: 30, label: "true")
        try process.run()
        process.waitUntilExit()
        watchdog.finish()
        XCTAssertFalse(watchdog.didStop)
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testAWatchdogWhoseProcessNeverStartedDoesNothing() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/nonexistent/tmp_rovodev_none")
        let watchdog = TestProcessWatchdog(process, seconds: 0.2, label: "never started")
        XCTAssertThrowsError(try process.run())
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(watchdog.didStop)
        watchdog.finish()
    }
}
