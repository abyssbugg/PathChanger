//
//  TestEnvironment.swift
//  PathChangerTests
//
//  Shared test-environment helpers.
//

import Darwin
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

/// Removes a directory a test created, or a path inside it, and nothing else. 2026-12-14: a cleanup that removed the
/// parent of a parent deleted /private/tmp itself, and with it every user-owned temporary file on the Mac. The
/// created directory must lie strictly inside a temporary root (/tmp, /var/tmp, the user's temporary directory), and
/// the target, links resolved, must be that directory or lie inside it; anything else is refused before removal.
enum TestDirectoryCleanup {
    enum Refusal: Error, Equatable {
        case createdDirectoryMissing(String)
        case createdDirectoryNotInsideATemporaryRoot(String)
        case targetOutsideTheCreatedDirectory(target: String, created: String)
        case unresolvable(path: String, errno: Int32)
    }

    /// Removes `target` through its resolved parent directory, so a link in the path cannot redirect the removal (a
    /// link that is the target itself is checked by where it leads and removed, not followed). A missing target is
    /// nothing to remove; any other failure to resolve a path is an error.
    static func remove(_ target: URL, createdAt directory: URL,
                       temporaryRoots: [String] = ["/tmp", "/var/tmp", NSTemporaryDirectory()],
                       remover: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws {
        guard let resolvedTarget = try resolve(target.path) else { return }
        guard let resolvedDirectory = try resolve(directory.path) else {
            throw Refusal.createdDirectoryMissing(directory.path)
        }
        let roots = try temporaryRoots.compactMap(resolve)
        guard !roots.contains(resolvedDirectory), roots.contains(where: { resolvedDirectory.hasPrefix($0 + "/") }) else {
            throw Refusal.createdDirectoryNotInsideATemporaryRoot(resolvedDirectory)
        }
        let isInside = { (path: String) in path == resolvedDirectory || path.hasPrefix(resolvedDirectory + "/") }
        guard isInside(resolvedTarget) else {
            throw Refusal.targetOutsideTheCreatedDirectory(target: resolvedTarget, created: resolvedDirectory)
        }
        guard let resolvedParent = try resolve(target.deletingLastPathComponent().path) else {
            throw Refusal.unresolvable(path: target.deletingLastPathComponent().path, errno: ENOENT)
        }
        let removal = URL(fileURLWithPath: resolvedParent, isDirectory: true).appendingPathComponent(target.lastPathComponent)
        guard isInside(removal.path) else {
            throw Refusal.targetOutsideTheCreatedDirectory(target: removal.path, created: resolvedDirectory)
        }
        try remover(removal)
    }

    /// For a `defer`: removes as `remove` does and fails the running test on a refusal or a removal error.
    static func removeOrFail(_ target: URL, createdAt directory: URL,
                             remover: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
                             file: StaticString = #filePath, line: UInt = #line) {
        do {
            try remove(target, createdAt: directory, remover: remover)
        } catch let refusal as Refusal {
            XCTFail("refused to remove \(target.path): \(refusal)", file: file, line: line)
        } catch {
            XCTFail("could not remove \(target.path): \(error)", file: file, line: line)
        }
    }

    /// realpath(3): nil when the path does not exist, a thrown error for any other failure.
    private static func resolve(_ path: String) throws -> String? {
        guard let resolved = realpath(path, nil) else {
            let code = errno
            if code == ENOENT { return nil }
            throw Refusal.unresolvable(path: path, errno: code)
        }
        defer { free(resolved) }
        return String(cString: resolved)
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

/// A subprocess a test waits for must not hang the suite (OI-THREADS follow-up, 2026-12-10). Start it right after a
/// successful `run()`: the limit counts from then on a monotonic clock. If the process is still running at the limit
/// it is sent SIGTERM and, `gracePeriod` later, SIGKILL, so a blocked `readDataToEndOfFile()` or `waitUntilExit()`
/// returns; `finish()` then fails the test, and it also fails when the wait itself ran past the limit. It runs on its
/// own thread, not a dispatch queue, because a full global thread pool is one way a test hangs.
///
/// Every decision to signal and its record happen under one lock, and a signal is sent only while the pid still names
/// the launched process (pid plus kernel start time, `ProcessIdentity`), so a pid reused after the process was reaped
/// is never signalled; the window left is between that check and `kill`, microseconds. Only the launched process is
/// signalled, not its process group: Foundation's `Process` cannot put the child in its own group before exec, and
/// replacing it with `posix_spawn` in every test that runs a script would be new risk. A grandchild that inherited a
/// pipe can therefore still hold a read open; read output from a file after the wait where that matters.
final class TestProcessWatchdog: @unchecked Sendable {
    static let defaultSeconds: TimeInterval = 120
    static let gracePeriod: Duration = .seconds(2)

    struct SentSignal {
        let signal: Int32
        let sentAt: ContinuousClock.Instant
    }

    let label: String
    let seconds: TimeInterval
    private let condition = NSCondition()
    private let watched: WatchedProcess
    private let identity: ProcessIdentity?
    private var finished = false
    private var expired = false
    private var signals: [SentSignal] = []

    /// Watches a process `run()` has already launched; the limit counts from now.
    init(watching process: Process, seconds: TimeInterval = TestProcessWatchdog.defaultSeconds, label: String) {
        self.label = label
        self.seconds = seconds
        watched = WatchedProcess(process: process)
        identity = ProcessIdentity(of: process)
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        let thread = Thread { [self] in watch(until: deadline) }
        thread.name = "TestProcessWatchdog: \(label)"
        thread.start()
    }

    private func watch(until deadline: ContinuousClock.Instant) {
        condition.lock()
        defer { condition.unlock() }
        while !finished {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            _ = condition.wait(until: Date().addingTimeInterval(Self.interval(min(remaining, .milliseconds(100)))))
        }
        guard !finished else { return }
        expired = true
        guard signalLocked(SIGTERM) else { return }
        let killAt = ContinuousClock.now.advanced(by: Self.gracePeriod)
        while isRunningLocked {
            let remaining = ContinuousClock.now.duration(to: killAt)
            guard remaining > .zero else {
                _ = signalLocked(SIGKILL)
                return
            }
            _ = condition.wait(until: Date().addingTimeInterval(Self.interval(min(remaining, .milliseconds(20)))))
        }
    }

    private var isRunningLocked: Bool {
        identity?.isStillRunning(watched.process) ?? false
    }

    /// Sends `signal` while the lock is held and only while the launched process is verified still running.
    private func signalLocked(_ signal: Int32) -> Bool {
        guard let identity, isRunningLocked else { return false }
        signals.append(SentSignal(signal: signal, sentAt: .now))
        kill(identity.pid, signal)
        return true
    }

    private static func interval(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private struct WatchedProcess: @unchecked Sendable {
        let process: Process
    }

    /// Whether the watchdog had to stop the process.
    var didStop: Bool {
        signalsSent.isEmpty == false
    }

    /// The signals sent, in order, with when each was sent.
    var signalsSent: [SentSignal] {
        condition.lock()
        defer { condition.unlock() }
        return signals
    }

    /// Ends the watch; fails the test if the limit passed first, whether or not the process had to be stopped.
    func finish(file: StaticString = #filePath, line: UInt = #line) {
        condition.lock()
        finished = true
        condition.broadcast()
        let wasExpired = expired
        let wasStopped = signals.isEmpty == false
        condition.unlock()
        if wasStopped {
            XCTFail("\(label): the process was still running after \(seconds) s and was stopped", file: file, line: line)
        } else if wasExpired {
            XCTFail("\(label): the wait ran past the \(seconds) s limit", file: file, line: line)
        }
    }
}

/// A launched process's pid and kernel start time, so a pid the system reused for another process is not taken for it.
struct ProcessIdentity: Equatable {
    let pid: pid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64

    init(pid: pid_t, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    init?(pid: pid_t) {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        self.init(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    init?(of process: Process) {
        guard process.isRunning else { return nil }
        self.init(pid: process.processIdentifier)
    }

    /// True while `process` runs and its pid still names the process this identity was read from.
    func isStillRunning(_ process: Process) -> Bool {
        process.isRunning && ProcessIdentity(pid: pid) == self
    }
}

extension TestProcessWatchdog {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var watchdogs: [ObjectIdentifier: TestProcessWatchdog] = [:]
    }
    private static let registry = Registry()

    /// Runs `process` and watches it from launch; wait for it with `waitUntilExit(_:)`. One line for `try process.run()`.
    static func run(_ process: Process, seconds: TimeInterval = defaultSeconds, label: String) throws {
        try process.run()
        let watchdog = TestProcessWatchdog(watching: process, seconds: seconds, label: label)
        registry.lock.lock()
        registry.watchdogs[ObjectIdentifier(process)] = watchdog
        registry.lock.unlock()
    }

    /// Whether `run(_:seconds:label:)` left a watch on `process` that `waitUntilExit(_:)` has not ended.
    static func isWatching(_ process: Process) -> Bool {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return registry.watchdogs[ObjectIdentifier(process)] != nil
    }

    /// Waits for `process` and fails the test if its watchdog had to stop it. A process started elsewhere gets a
    /// watch from now when `label` is given. One line for `process.waitUntilExit()`.
    static func waitUntilExit(_ process: Process, label: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        registry.lock.lock()
        var watchdog = registry.watchdogs[ObjectIdentifier(process)]
        registry.lock.unlock()
        if watchdog == nil, let label {
            watchdog = TestProcessWatchdog(watching: process, label: label)
        }
        process.waitUntilExit()
        registry.lock.lock()
        registry.watchdogs[ObjectIdentifier(process)] = nil
        registry.lock.unlock()
        watchdog?.finish(file: file, line: line)
    }

    /// The output streams `runCapturing(_:of:seconds:label:)` sends to its file; both share one file in written order.
    enum CapturedOutput {
        case standardOutput, standardError, standardOutputAndError
    }

    /// Runs `process` under a watchdog, waits for it and returns what it wrote to `output`. The output goes through a
    /// file read after the bounded wait, not a pipe read before it, so a child that keeps the descriptor open (a
    /// background grandchild) cannot block the test.
    static func runCapturing(
        _ output: CapturedOutput, of process: Process, seconds: TimeInterval = defaultSeconds, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pathchanger-test-output-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if output != .standardError { process.standardOutput = handle }
        if output != .standardOutput { process.standardError = handle }
        try run(process, seconds: seconds, label: label)
        waitUntilExit(process, file: file, line: line)
        return try Data(contentsOf: url)
    }

    /// `runCapturing(.standardError, of:)` as text.
    static func runCapturingStandardError(
        _ process: Process, seconds: TimeInterval = defaultSeconds, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let data = try runCapturing(.standardError, of: process, seconds: seconds, label: label, file: file, line: line)
        return String(bytes: data, encoding: .utf8) ?? ""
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
        try process.run()
        let watchdog = TestProcessWatchdog(watching: process, seconds: 0.5, label: "sleep 20")
        _ = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        process.waitUntilExit()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the read and the wait return soon after the limit")
        XCTAssertTrue(watchdog.didStop)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }

    func testAProcessThatIgnoresSIGTERMIsKilledOnlyAfterTheGracePeriod() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; echo ready; exec /bin/sleep 20"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard Self.firstLine(of: output.fileHandleForReading, within: 5) == "ready" else {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            return XCTFail("the shell did not report that it ignores SIGTERM")
        }
        let watchdog = TestProcessWatchdog(watching: process, seconds: 0.3, label: "ignores SIGTERM")
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
        let signals = watchdog.signalsSent
        XCTAssertEqual(signals.map(\.signal), [SIGTERM, SIGKILL])
        if signals.count == 2 {
            XCTAssertGreaterThanOrEqual(
                signals[0].sentAt.duration(to: signals[1].sentAt), .milliseconds(1900),
                "SIGKILL waits the 2 s grace period after SIGTERM"
            )
        }
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        XCTExpectFailure("the stopped process fails the test") {
            watchdog.finish()
        }
    }

    /// The first line `handle` delivers, or nil if none arrives within `seconds`; read on its own thread.
    private static func firstLine(of handle: FileHandle, within seconds: TimeInterval) -> String? {
        final class Box: @unchecked Sendable { var text = "" }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Thread {
            var data = Data()
            while data.contains(0x0A) == false {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            box.text = String(bytes: data, encoding: .utf8) ?? ""
            done.signal()
        }.start()
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        return box.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testFinishFailsTheTestWhenTheProcessHadToBeStopped() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        try process.run()
        let watchdog = TestProcessWatchdog(watching: process, seconds: 0.3, label: "sleep 20")
        process.waitUntilExit()
        XCTExpectFailure("finish() reports the stopped process") {
            watchdog.finish()
        }
    }

    func testFinishAfterTheLimitFailsEvenWhenTheProcessHadAlreadyExited() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let watchdog = TestProcessWatchdog(watching: process, seconds: 0.1, label: "true")
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertFalse(watchdog.didStop, "nothing is signalled once the process has exited")
        XCTExpectFailure("a wait that ran past the limit fails the test") {
            watchdog.finish()
        }
    }

    func testAProcessThatExitsInTimeIsLeftAlone() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        let watchdog = TestProcessWatchdog(watching: process, seconds: 30, label: "true")
        process.waitUntilExit()
        watchdog.finish()
        XCTAssertFalse(watchdog.didStop)
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testARunThatFailsToLaunchLeavesNoWatch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/nonexistent/tmp_rovodev_none")
        XCTAssertThrowsError(try TestProcessWatchdog.run(process, seconds: 0.2, label: "never started"))
        XCTAssertFalse(TestProcessWatchdog.isWatching(process))
    }

    func testAnIdentityNamesItsProcessOnlyWhileThatProcessRuns() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        try process.run()
        let identity = try XCTUnwrap(ProcessIdentity(of: process))
        XCTAssertEqual(identity.pid, process.processIdentifier)
        XCTAssertTrue(identity.isStillRunning(process))
        let reused = ProcessIdentity(
            pid: identity.pid, startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds &+ 1
        )
        XCTAssertFalse(reused.isStillRunning(process), "a pid that now names a process started at another time is not it")
        process.terminate()
        process.waitUntilExit()
        XCTAssertFalse(identity.isStillRunning(process))
        XCTAssertNil(ProcessIdentity(of: process))
    }

    func testStandardErrorIsReadAfterTheWaitSoAGrandchildHoldingItCannotBlock() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo oops >&2; /bin/sleep 3 &"]
        process.standardOutput = FileHandle.nullDevice
        let started = ContinuousClock.now
        let errorOutput = try TestProcessWatchdog.runCapturingStandardError(process, label: "sh with a background sleep")
        XCTAssertLessThan(started.duration(to: .now), .seconds(2), "the grandchild's open descriptor does not hold the read")
        XCTAssertEqual(errorOutput, "oops\n")
        XCTAssertEqual(process.terminationStatus, 0)
    }

    func testStandardOutputIsReadAfterTheWaitSoAGrandchildHoldingItCannotBlock() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The grandchild holds standard output for 30 s, far past the 15 s bound, so only a read that waits for it
        // fails; a slow host's process start-up and scheduling stay far inside the bound (PR 10 review). It prints
        // its PID so the test ends it.
        process.arguments = ["-c", "echo out; /bin/sleep 30 & echo $!"]
        process.standardError = FileHandle.nullDevice
        let started = ContinuousClock.now
        let output = try TestProcessWatchdog.runCapturing(.standardOutput, of: process, label: "sh with a background sleep")
        let elapsed = started.duration(to: .now)
        let lines = (String(bytes: output, encoding: .utf8) ?? "").split(separator: "\n").map(String.init)
        if let pid = lines.last.flatMap({ pid_t($0) }), pid > 1 { kill(pid, SIGTERM) }
        XCTAssertLessThan(elapsed, .seconds(15), "the grandchild's open descriptor does not hold the read")
        XCTAssertEqual(lines.count, 2, "the output line and the grandchild's PID: \(lines)")
        XCTAssertEqual(lines.first, "out")
    }

    func testStandardOutputAndErrorShareOneFileInTheOrderWritten() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo one; echo two >&2; echo three"]
        let output = try TestProcessWatchdog.runCapturing(.standardOutputAndError, of: process, label: "sh both streams")
        XCTAssertEqual(String(bytes: output, encoding: .utf8), "one\ntwo\nthree\n")
        XCTAssertEqual(process.terminationStatus, 0)
    }
}

/// 2026-12-14: a cleanup that removed the parent of a parent deleted /private/tmp itself, and with it every
/// user-owned temporary file on the Mac. These checks run with a recording remover, so nothing real is removed.
final class TestDirectoryCleanupTests: XCTestCase {
    private var created: URL!
    private var removed: [URL] = []

    override func setUpWithError() throws {
        created = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pathchanger-cleanup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: created.appendingPathComponent("inside"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // The one real removal here: this test's own directory, through the guard.
        try TestDirectoryCleanup.remove(created, createdAt: created)
    }

    private func attempt(_ target: URL, createdAt directory: URL? = nil) throws {
        try TestDirectoryCleanup.remove(target, createdAt: directory ?? created) { self.removed.append($0) }
    }

    private func assertRefused(_ target: URL, createdAt directory: URL? = nil,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try attempt(target, createdAt: directory), target.path, file: file, line: line) {
            XCTAssertTrue($0 is TestDirectoryCleanup.Refusal, "\($0)", file: file, line: line)
        }
        XCTAssertEqual(removed, [], "nothing may be removed for \(target.path)", file: file, line: line)
    }

    func testRemovesTheCreatedDirectoryAndPathsInsideIt() throws {
        try attempt(created)
        try attempt(created.appendingPathComponent("inside"))
        XCTAssertEqual(removed.map(\.lastPathComponent), [created.lastPathComponent, "inside"])
    }

    func testRefusesTheTemporaryRootsThemselves() {
        // The 2026-12-14 shape: two parents up from <created>/location-helper is /private/tmp.
        assertRefused(created.appendingPathComponent("location-helper").deletingLastPathComponent()
            .deletingLastPathComponent())
        for root in ["/tmp", "/private/tmp", "/var/tmp", NSTemporaryDirectory(), "/"] {
            assertRefused(URL(fileURLWithPath: root, isDirectory: true))
            assertRefused(URL(fileURLWithPath: root, isDirectory: true),
                          createdAt: URL(fileURLWithPath: root, isDirectory: true))
        }
    }

    func testRefusesAnythingOutsideTheCreatedDirectory() throws {
        let sibling = created.deletingLastPathComponent().appendingPathComponent(created.lastPathComponent + "-sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? TestDirectoryCleanup.remove(sibling, createdAt: sibling) }
        assertRefused(sibling)
        // A link inside the created directory that leads out of it.
        let link = created.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)
        assertRefused(link)
        // A created directory that is not inside a temporary root.
        assertRefused(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                      createdAt: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
    }

    func testAMissingTargetIsNotRemovedAndNotAnError() throws {
        try attempt(created.appendingPathComponent("never-made"))
        XCTAssertEqual(removed, [])
    }

    // PR 6 review: a temporary root can lie inside another (TMPDIR under /tmp); it is still a root, never a test's own.
    func testRefusesACreatedDirectoryThatIsItselfATemporaryRoot() {
        XCTAssertThrowsError(try TestDirectoryCleanup.remove(created, createdAt: created,
                                                            temporaryRoots: ["/private/tmp", created.path]) {
            self.removed.append($0)
        })
        XCTAssertEqual(removed, [])
    }

    // PR 6 review: the removal goes through resolved parents, so a link in the path cannot redirect it.
    func testRemovesThroughResolvedParents() throws {
        let real = created.appendingPathComponent("real")
        let linked = created.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        try Data().write(to: real.appendingPathComponent("file"))
        try attempt(linked.appendingPathComponent("file"))
        XCTAssertEqual(removed.map(\.path), [real.appendingPathComponent("file").path])
    }

    // PR 6 review: only a missing target is "nothing to remove"; any other resolution failure is an error.
    func testATargetThatCannotBeResolvedIsAnError() throws {
        let locked = created.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0)], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: locked.path)
        }
        XCTAssertThrowsError(try attempt(locked.appendingPathComponent("inside")))
        XCTAssertEqual(removed, [])
    }

    // PR 6 review: a cleanup that cannot remove its directory fails the test instead of passing silently.
    func testRemoveOrFailReportsARemovalError() {
        XCTExpectFailure("the removal error must be reported") {
            TestDirectoryCleanup.removeOrFail(created, createdAt: created, remover: { _ in
                throw CocoaError(.fileWriteNoPermission)
            })
        }
    }
}
