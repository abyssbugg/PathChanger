//
//  SystemDiagnosticsTests.swift
//  PathChangerTests
//
//  Diagnostics is read-only: it never sends a location, never starts or stops a tunnel
//  or the location helper, and reports a check as failed unless its command exited 0.
//

import XCTest
@testable import PathChanger

/// Records every command Diagnostics runs and answers from a script.
private final class RecordingDiagnosticsRunner: DiagnosticsCommandRunning, @unchecked Sendable {
    struct Command: Equatable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var recorded: [Command] = []
    private let respond: @Sendable ([String]) -> BoundedProcessResult
    private let respondSeparated: (@Sendable ([String]) -> BoundedSeparatedProcessResult)?

    init(
        respond: @escaping @Sendable ([String]) -> BoundedProcessResult,
        respondSeparated: (@Sendable ([String]) -> BoundedSeparatedProcessResult)? = nil
    ) {
        self.respond = respond
        self.respondSeparated = respondSeparated
    }

    var commands: [Command] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(executable: String, arguments: [String]) async -> BoundedProcessResult {
        lock.lock()
        recorded.append(Command(executable: executable, arguments: arguments))
        lock.unlock()
        return respond(arguments)
    }

    func runSeparatingStreams(executable: String, arguments: [String]) async -> BoundedSeparatedProcessResult {
        if let respondSeparated {
            lock.lock()
            recorded.append(Command(executable: executable, arguments: arguments))
            lock.unlock()
            return respondSeparated(arguments)
        }
        let merged = await run(executable: executable, arguments: arguments)
        return BoundedSeparatedProcessResult(termination: merged.termination, stdout: merged.output, stderr: "")
    }
}

/// Holds every command until its task is cancelled, then answers as the bounded runner does.
private final class CancellableDiagnosticsRunner: DiagnosticsCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var cancelled = 0

    var startedCount: Int { lock.lock(); defer { lock.unlock() }; return started }
    var cancelledCount: Int { lock.lock(); defer { lock.unlock() }; return cancelled }

    func run(executable: String, arguments: [String]) async -> BoundedProcessResult {
        lock.lock()
        started += 1
        lock.unlock()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        lock.lock()
        cancelled += 1
        lock.unlock()
        return BoundedProcessResult(termination: .cancelled, output: "")
    }
}

/// Command answers shared by the tests (nonisolated: the runner calls them off the main actor).
private enum Fixture {
    static let allCapabilities = PythonPathResolver.requiredPymobiledevice3Capabilities.sorted()

    /// A two-package tested lock and the inventory of a runtime built from it (P1-2b).
    static let lockText = "pymobiledevice3==11.49.1 --hash=sha256:\(String(repeating: "a", count: 64))\n"
        + "six==1.17.0 --hash=sha256:\(String(repeating: "b", count: 64))\n"
    static let matchingInventory = #"{"pip": "25.3", "pymobiledevice3": "11.49.1", "six": "1.17.0"}"#

    static func capabilityJSON(_ capabilities: [String], version: String = "11.49.1") -> String {
        let list = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"version\":\"\(version)\",\"capabilities\":[\(list)]}\n"
    }

    /// Every command succeeds the way a healthy machine answers it.
    static func healthyResponse(_ arguments: [String]) -> BoundedProcessResult {
        switch arguments {
        case SystemDiagnostics.pythonVersionArguments:
            return BoundedProcessResult(termination: .exited(0), output: "Python 3.13.14\n")
        case SystemDiagnostics.capabilityProbeArguments:
            return BoundedProcessResult(termination: .exited(0), output: capabilityJSON(allCapabilities))
        case SystemDiagnostics.usbmuxListUSBArguments:
            // `usbmux list --simple`: UDIDs only, as pymobiledevice3 11.49.1 prints them.
            return BoundedProcessResult(termination: .exited(0), output: "[]\n")
        case SystemDiagnostics.usbmuxListNetworkArguments:
            return BoundedProcessResult(
                termination: .exited(0),
                output: "[\n    \"00008110-001A2B3C4D5E6F70\"\n]\n"
            )
        case SystemDiagnostics.runtimeInventoryArguments:
            return BoundedProcessResult(termination: .exited(0), output: matchingInventory + "\n")
        default:
            // Anything else would be a command Diagnostics must not run; answer as a
            // device would so that only the command list can catch it.
            return BoundedProcessResult(termination: .exited(0), output: "")
        }
    }
}

@MainActor
final class SystemDiagnosticsTests: XCTestCase {
    private let deviceID = "00008110-001A2B3C4D5E6F70"
    private let pythonPath = "/tmp/tmp_rovodev_runtime/bin/python3"

    /// The state in which the old Diagnostics ran its location-injection test: runtime
    /// and pymobiledevice3 fine, a live device connection, a selected device.
    private func connectedSnapshot(lane: String? = "remotePairingRSD") -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(
            pythonPath: pythonPath,
            selectedDevice: .init(id: deviceID, displayName: "Test iPhone", transport: .wifi, productVersion: "27.2"),
            desiredCoordinate: LocationCoordinate(latitude: 35.0, longitude: 139.0),
            helperProcessID: 4242,
            tunnelState: .running,
            tunnelInfo: TunnelInfo(
                rsdAddress: "",
                rsdPort: 0,
                mode: .wifi,
                interface: nil,
                processId: 4242,
                channel: .helperUserspace,
                deviceId: deviceID
            ),
            heldLocationLane: lane
        )
    }

    private func idleSnapshot() -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(
            pythonPath: pythonPath,
            selectedDevice: .init(id: deviceID, displayName: "Test iPhone", transport: .wifi, productVersion: "27.2"),
            desiredCoordinate: nil,
            helperProcessID: nil,
            tunnelState: .idle,
            tunnelInfo: nil,
            heldLocationLane: nil
        )
    }

    private func diagnostics(
        runner: RecordingDiagnosticsRunner,
        diskImage: @escaping SystemDiagnostics.DiskImageStatusQuery = { _, _ in .mounted },
        lockText: String? = Fixture.lockText
    ) -> SystemDiagnostics {
        SystemDiagnostics(runner: runner, diskImageStatus: diskImage, lockText: lockText)
    }

    private func result(_ name: String, in results: [DiagnosticResult]) -> DiagnosticResult? {
        results.first { $0.name == name }
    }

    // MARK: - Read-only

    func testNeverBuildsALocationCommandEvenWhenEveryPrerequisitePasses() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        _ = await diagnostics(runner: runner).run(connectedSnapshot())

        XCTAssertFalse(runner.commands.isEmpty)
        for command in runner.commands {
            XCTAssertEqual(command.executable, pythonPath)
            for forbidden in ["simulate-location", "dvt", "developer", "set", "clear", "auto-mount",
                              "start-tunnel", "tunneld", "remotepairing", "wifi-connections"] {
                XCTAssertFalse(
                    command.arguments.contains(forbidden),
                    "Diagnostics ran a device-changing command: \(command.arguments)"
                )
            }
        }
        // Exactly the read-only commands, each once.
        XCTAssertEqual(runner.commands.map(\.arguments), [
            SystemDiagnostics.pythonVersionArguments,
            SystemDiagnostics.capabilityProbeArguments,
            SystemDiagnostics.runtimeInventoryArguments,
            SystemDiagnostics.usbmuxListUSBArguments,
            SystemDiagnostics.usbmuxListNetworkArguments,
        ])
    }

    func testNoCheckClaimsALocationInjection() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        XCTAssertNil(result("Location Injection", in: results))
        XCTAssertFalse(results.contains { $0.message.contains("0.0, 0.0") })
    }

    func testDiagnosticsSourcesNeverMentionTheSimulateLocationCommand() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for path in ["PathChanger/UI/DiagnosticsView.swift", "PathChanger/Core/SystemDiagnostics.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(source.contains("simulate-location"), "\(path) builds a location command")
            XCTAssertFalse(source.contains("locationConnectionArguments"), "\(path) builds a device command")
        }
    }

    // MARK: - Exit status, deadline

    func testNonZeroExitFailsTheCheck() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.pythonVersionArguments {
                return BoundedProcessResult(termination: .exited(1), output: "Python 3.13.14\n")
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let python = result("Python runtime", in: results)
        XCTAssertEqual(python?.status, .failure)
        XCTAssertTrue(python?.message.contains("exited with status 1") ?? false, python?.message ?? "")
    }

    func testTimeoutFailsTheCheck() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.capabilityProbeArguments {
                return BoundedProcessResult(termination: .timedOut, output: "")
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let probe = result("pymobiledevice3", in: results)
        XCTAssertEqual(probe?.status, .failure)
        XCTAssertTrue(probe?.message.contains("did not finish in time") ?? false, probe?.message ?? "")
    }

    func testUsbmuxListFailureFailsItsCheck() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.usbmuxListNetworkArguments {
                return BoundedProcessResult(termination: .exited(2), output: "Traceback ...\n")
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let usbmux = result("usbmux", in: results)
        XCTAssertEqual(usbmux?.status, .failure)
        XCTAssertTrue(usbmux?.message.contains("usbmuxd") ?? false, usbmux?.message ?? "")
    }

    // MARK: - Capability probe

    func testAllSixCapabilitiesPass() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let probe = result("pymobiledevice3", in: results)
        XCTAssertEqual(probe?.status, .success)
        XCTAssertTrue(probe?.message.contains("11.49.1") ?? false, probe?.message ?? "")
    }

    func testAMissingCapabilityFailsAndIsNamed() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.capabilityProbeArguments {
                let partial = Fixture.allCapabilities.filter { $0 != "location_simulation" }
                return BoundedProcessResult(termination: .exited(0), output: Fixture.capabilityJSON(partial))
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let probe = result("pymobiledevice3", in: results)
        XCTAssertEqual(probe?.status, .failure)
        XCTAssertTrue(probe?.message.contains("location_simulation") ?? false, probe?.message ?? "")
    }

    // MARK: - Helper, connection, Developer Disk Image

    func testHelperAndConnectionAreReportedFromAppStateWithTheirLane() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let helper = result("Location helper", in: results)
        XCTAssertEqual(helper?.status, .success)
        XCTAssertTrue(helper?.message.contains("4242") ?? false, helper?.message ?? "")
        let connection = result("Device connection", in: results)
        XCTAssertEqual(connection?.status, .success)
        XCTAssertTrue(connection?.message.contains("remotePairingRSD") ?? false, connection?.message ?? "")
    }

    func testNoHelperAndNoConnectionAreWarningsAndAskNothing() async {
        var diskImageQueries = 0
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner, diskImage: { _, _ in
            diskImageQueries += 1
            return .mounted
        }).run(idleSnapshot())

        XCTAssertEqual(diskImageQueries, 0, "with no open connection the helper must not be asked")
        XCTAssertEqual(result("Location helper", in: results)?.status, .warning)
        XCTAssertEqual(result("Device connection", in: results)?.status, .warning)
        XCTAssertEqual(result("Developer Disk Image", in: results)?.status, .warning)
    }

    func testDiskImageIsAskedOverTheOpenConnectionForTheSelectedDevice() async {
        var asked: [(String, LocationTransport)] = []
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner, diskImage: { id, transport in
            asked.append((id, transport))
            return .notMounted
        }).run(connectedSnapshot())

        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.0, deviceID)
        XCTAssertEqual(asked.first?.1, .wifi)
        XCTAssertEqual(result("Developer Disk Image", in: results)?.status, .failure)
    }

    func testDiskImageMountedPasses() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner, diskImage: { _, _ in .mounted }).run(connectedSnapshot())
        XCTAssertEqual(result("Developer Disk Image", in: results)?.status, .success)
    }

    func testAConnectionForAnotherDeviceIsNotThisDevicesConnection() async {
        var diskImageQueries = 0
        var snapshot = connectedSnapshot()
        snapshot.tunnelInfo = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: "00008110-FFFFFFFFFFFFFFFF"
        )
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner, diskImage: { _, _ in
            diskImageQueries += 1
            return .mounted
        }).run(snapshot)
        XCTAssertEqual(diskImageQueries, 0)
        XCTAssertEqual(result("Device connection", in: results)?.status, .warning)
    }

    func testATunnelErrorIsAFailure() async {
        var snapshot = idleSnapshot()
        snapshot.tunnelState = .error("Could not connect to the device")
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner).run(snapshot)
        let connection = result("Device connection", in: results)
        XCTAssertEqual(connection?.status, .failure)
        XCTAssertTrue(connection?.message.contains("Could not connect to the device") ?? false)
    }

    // MARK: - Cancellation

    /// Review 2026-11-03 issue 6: closing the Diagnostics sheet must stop its run. A
    /// cancelled run cancels the command in flight and starts no further command.
    func testACancelledRunCancelsItsCommandAndStartsNoOther() async throws {
        let runner = CancellableDiagnosticsRunner()
        let diagnostics = SystemDiagnostics(runner: runner, diskImageStatus: { _, _ in .mounted })
        let snapshot = connectedSnapshot()
        let run = Task { await diagnostics.run(snapshot) }
        let deadline = Date().addingTimeInterval(5)
        while runner.startedCount < 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(runner.startedCount, 1)

        run.cancel()
        _ = await run.value

        XCTAssertEqual(runner.cancelledCount, 1, "the cancellation reached the command in flight")
        XCTAssertEqual(runner.startedCount, 1, "no command started after the cancellation")
    }

    // MARK: - usbmux

    /// Review 2026-11-03 issue 5: `usbmux list` without `--simple` opens a lockdown
    /// session on every listed phone, and one unreachable network device failed the whole
    /// check. Only usbmuxd's own list is read.
    func testTheUsbmuxCheckNeverOpensALockdownSession() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        _ = await diagnostics(runner: runner).run(connectedSnapshot())
        let usbmuxCommands = runner.commands.filter { $0.arguments.contains("usbmux") }
        XCTAssertFalse(usbmuxCommands.isEmpty)
        for command in usbmuxCommands {
            XCTAssertTrue(command.arguments.contains("--simple"), "\(command.arguments) connects to lockdownd")
        }
    }

    func testAnEmptyUsbmuxListIsAWarningNotAFailure() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.usbmuxListUSBArguments
                || arguments == SystemDiagnostics.usbmuxListNetworkArguments {
                return BoundedProcessResult(termination: .exited(0), output: "[]\n")
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        XCTAssertEqual(result("usbmux", in: results)?.status, .warning)
    }

    func testAPhoneListedOverUSBAndNetworkSaysBoth() async {
        let runner = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.usbmuxListUSBArguments {
                return BoundedProcessResult(termination: .exited(0), output: "[\"00008110-001A2B3C4D5E6F70\"]\n")
            }
            return Fixture.healthyResponse(arguments)
        }
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let usbmux = result("usbmux", in: results)
        XCTAssertEqual(usbmux?.status, .success)
        XCTAssertTrue(usbmux?.message.contains("Network and USB") ?? false, usbmux?.message ?? "")
    }

    func testTheSimpleListParserReadsUDIDsOnly() {
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers("[\n    \"00008110-001A2B3C4D5E6F70\"\n]\n"),
                       ["00008110-001A2B3C4D5E6F70"])
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers("[]"), [])
        XCTAssertNil(SystemDiagnostics.usbmuxIdentifiers("Traceback (most recent call last)"))
    }

    /// AUDIT-17 / PR #18 review: single-pass O(n) bracket matching avoids quadratic work on
    /// malformed runs of `[`, prefers the final valid JSON string array over earlier warning
    /// arrays, and `checkUsbmux` parses stdout separately from stderr.
    func testUsbmuxIdentifiersIgnoresBracketedStderrNoise() {
        let withPrefix = "[WARNING] deprecated call\n[\n    \"00008110-001A2B3C4D5E6F70\"\n]\n"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(withPrefix), ["00008110-001A2B3C4D5E6F70"])
        let withSuffix = "[\n    \"00008110-001A2B3C4D5E6F70\"\n]\n[INFO] finished\n"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(withSuffix), ["00008110-001A2B3C4D5E6F70"])
        let withEarlierEmptyArray = "[]\n[\"00008110-001A2B3C4D5E6F70\"]\n"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(withEarlierEmptyArray), ["00008110-001A2B3C4D5E6F70"])
        let withEarlierStringArray = "[\"warning\"]\n[\"00008110-001A2B3C4D5E6F70\"]\n"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(withEarlierStringArray), ["00008110-001A2B3C4D5E6F70"])
        let malformedPrefix = String(repeating: "[", count: 20_000) + "[\"00008110-001A2B3C4D5E6F70\"]"
        let startedAt = Date()
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(malformedPrefix), ["00008110-001A2B3C4D5E6F70"])
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.0, "usbmuxIdentifiers must stay linear on unmatched `[` runs")
        XCTAssertNil(SystemDiagnostics.usbmuxIdentifiers("] ["))
    }

    /// PR #18 round-2 review: an unpaired quote before the array must not hide the valid
    /// device list, and deeply balanced nested non-string arrays must be rejected without
    /// quadratic copying or decoding.
    func testUsbmuxIdentifiersHandlesUnpairedQuotesAndDeepBalancedNonStringArrays() {
        let unpairedQuotePriorLine = "warning: unclosed \"quote in banner\n[\"00008110-001A2B3C4D5E6F70\"]\n"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(unpairedQuotePriorLine), ["00008110-001A2B3C4D5E6F70"])

        let unpairedQuoteSameLine = "warning: unexpected \" before [\"00008110-001A2B3C4D5E6F70\"]"
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(unpairedQuoteSameLine), ["00008110-001A2B3C4D5E6F70"])

        let quotedBracketsAndEscapes = #"["id-[0]", "escaped-\"quote\""]"#
        XCTAssertEqual(SystemDiagnostics.usbmuxIdentifiers(quotedBracketsAndEscapes), ["id-[0]", "escaped-\"quote\""])

        let balancedNestedNonString = String(repeating: "[", count: 20_000) + "0" + String(repeating: "]", count: 20_000)
        let nestedStartedAt = Date()
        XCTAssertNil(SystemDiagnostics.usbmuxIdentifiers(balancedNestedNonString))
        XCTAssertLessThan(
            Date().timeIntervalSince(nestedStartedAt),
            0.5,
            "balanced nested non-string arrays must be rejected without quadratic copying"
        )
    }

    func testCheckUsbmuxIgnoresJsonArrayPrintedToStderr() async {
        let runner = RecordingDiagnosticsRunner(
            respond: Fixture.healthyResponse,
            respondSeparated: { arguments in
                if arguments == SystemDiagnostics.usbmuxListNetworkArguments {
                    return BoundedSeparatedProcessResult(
                        termination: .exited(0),
                        stdout: "[\"00008110-001A2B3C4D5E6F70\"]\n",
                        stderr: "[]\n[\"stderr-warning\"]\n"
                    )
                }
                if arguments == SystemDiagnostics.usbmuxListUSBArguments {
                    return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "[]\n", stderr: "[\"stderr-usb\"]\n")
                }
                let merged = Fixture.healthyResponse(arguments)
                return BoundedSeparatedProcessResult(termination: merged.termination, stdout: merged.output, stderr: "")
            }
        )
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let usbmux = result("usbmux", in: results)
        XCTAssertEqual(usbmux?.status, .success)
        XCTAssertTrue(usbmux?.message.contains("Network") ?? false, usbmux?.message ?? "")
        XCTAssertFalse(usbmux?.message.contains("USB") ?? true, "stderr array on USB call must not pollute device list")
    }

    func testUsbmuxReportsHowItListsTheSelectedPhone() async {
        let runner = RecordingDiagnosticsRunner(respond: Fixture.healthyResponse)
        let results = await diagnostics(runner: runner).run(connectedSnapshot())
        let usbmux = result("usbmux", in: results)
        XCTAssertEqual(usbmux?.status, .success)
        XCTAssertTrue(usbmux?.message.contains("Network") ?? false, usbmux?.message ?? "")
        XCTAssertFalse(usbmux?.message.contains(deviceID) ?? true, "no device identifier on screen")
    }
}

// MARK: - Tested lock notice (P1-2b)

/// The runtime is compared with the bundled tested lock. A difference is a warning that
/// recommends a rebuild; Diagnostics never rebuilds, installs or blocks anything.
extension SystemDiagnosticsTests {
    private func lockResult(
        inventory: String?,
        lockText: String? = Fixture.lockText
    ) async -> (DiagnosticResult?, [[String]]) {
        let runner = RecordingDiagnosticsRunner { arguments in
            guard arguments == SystemDiagnostics.runtimeInventoryArguments else { return Fixture.healthyResponse(arguments) }
            guard let inventory else { return BoundedProcessResult(termination: .exited(1), output: "Traceback") }
            return BoundedProcessResult(termination: .exited(0), output: "a warning on stderr\n" + inventory + "\n")
        }
        let results = await diagnostics(runner: runner, lockText: lockText).run(idleSnapshot())
        return (result("Tested lock", in: results), runner.commands.map(\.arguments))
    }

    func testTestedLockMatchesARuntimeBuiltFromIt() async throws {
        let (lock, _) = await lockResult(inventory: Fixture.matchingInventory)
        let result = try XCTUnwrap(lock)
        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.message.contains("pymobiledevice3 11.49.1"), result.message)
        XCTAssertNil(result.recoveryAction)
    }

    func testTestedLockRecommendsARebuildWhenAVersionDiffers() async throws {
        let (lock, _) = await lockResult(inventory: #"{"pymobiledevice3": "11.49.1", "six": "1.16.0"}"#)
        let result = try XCTUnwrap(lock)
        XCTAssertEqual(result.status, .warning, "a difference warns; it never fails or blocks")
        XCTAssertTrue(result.message.hasPrefix("Rebuild recommended"), result.message)
        XCTAssertTrue(result.message.contains("six 1.16.0"), result.message)
        XCTAssertTrue(result.recoveryAction?.contains("Install pymobiledevice3") == true, "\(result.recoveryAction ?? "nil")")
    }

    /// The owner's runtime holds pyusb and srptools, which the lock does not list.
    func testTestedLockRecommendsARebuildForPackagesOutsideTheLock() async throws {
        let inventory = #"{"pymobiledevice3": "11.49.1", "six": "1.17.0", "pyusb": "1.3.1", "srptools": "1.0.1"}"#
        let (lock, _) = await lockResult(inventory: inventory)
        let result = try XCTUnwrap(lock)
        XCTAssertEqual(result.status, .warning)
        XCTAssertTrue(result.message.hasPrefix("Rebuild recommended"), result.message)
        XCTAssertTrue(result.message.contains("pyusb 1.3.1") && result.message.contains("srptools 1.0.1"), result.message)
    }

    func testTestedLockWarnsWhenTheInventoryCannotBeRead() async throws {
        let (failed, _) = await lockResult(inventory: nil)
        XCTAssertEqual(try XCTUnwrap(failed).status, .warning)
        let (garbled, _) = await lockResult(inventory: "not json")
        XCTAssertEqual(try XCTUnwrap(garbled).status, .warning)
    }

    func testTestedLockWarnsWithoutRunningAnythingWhenTheAppHasNoLock() async throws {
        let (lock, commands) = await lockResult(inventory: Fixture.matchingInventory, lockText: nil)
        XCTAssertEqual(try XCTUnwrap(lock).status, .warning)
        XCTAssertFalse(commands.contains(SystemDiagnostics.runtimeInventoryArguments))
    }

    /// Warn only: the check runs the read-only inventory once and never pip, install or a rebuild.
    func testTestedLockNeverInstallsOrRebuilds() async {
        let (_, commands) = await lockResult(inventory: #"{"pymobiledevice3": "11.48.0", "six": "1.17.0"}"#)
        XCTAssertEqual(commands.filter { $0 == SystemDiagnostics.runtimeInventoryArguments }.count, 1)
        for arguments in commands {
            XCTAssertFalse(arguments.contains("pip") || arguments.contains("install") || arguments.contains("venv"), "\(arguments)")
        }
    }

    /// AUDIT-17 / PR #18 review: Python-runtime, pymobiledevice3-capability, and tested-lock
    /// failures advertise an in-app rebuild ONLY when the bundled tested lock is readable.
    func testTestedLockSetsOffersRuntimeRebuildOnlyWhenRebuildIsActionable() async throws {
        let (drift, _) = await lockResult(inventory: #"{"pymobiledevice3": "11.49.1", "six": "1.16.0"}"#)
        XCTAssertTrue(try XCTUnwrap(drift).offersRuntimeRebuild)
        let (unreadable, _) = await lockResult(inventory: nil)
        XCTAssertTrue(try XCTUnwrap(unreadable).offersRuntimeRebuild)
        let (matching, _) = await lockResult(inventory: Fixture.matchingInventory)
        XCTAssertFalse(try XCTUnwrap(matching).offersRuntimeRebuild)
        let (noLock, _) = await lockResult(inventory: Fixture.matchingInventory, lockText: nil)
        XCTAssertFalse(try XCTUnwrap(noLock).offersRuntimeRebuild)

        let brokenPythonAndCaps = RecordingDiagnosticsRunner { arguments in
            if arguments == SystemDiagnostics.pythonVersionArguments {
                return BoundedProcessResult(termination: .launchFailed("missing"), output: "")
            }
            if arguments == SystemDiagnostics.capabilityProbeArguments {
                return BoundedProcessResult(termination: .exited(0), output: #"{"version":"11.49.1","capabilities":["dvt_provider"]}"#)
            }
            return Fixture.healthyResponse(arguments)
        }
        let withLock = await diagnostics(runner: brokenPythonAndCaps, lockText: Fixture.lockText).run(idleSnapshot())
        XCTAssertTrue(try XCTUnwrap(result("Python runtime", in: withLock)).offersRuntimeRebuild)
        XCTAssertTrue(try XCTUnwrap(result("pymobiledevice3", in: withLock)).offersRuntimeRebuild)

        let withoutLock = await diagnostics(runner: brokenPythonAndCaps, lockText: nil).run(idleSnapshot())
        XCTAssertFalse(try XCTUnwrap(result("Python runtime", in: withoutLock)).offersRuntimeRebuild)
        XCTAssertFalse(try XCTUnwrap(result("pymobiledevice3", in: withoutLock)).offersRuntimeRebuild)
    }
}

final class DiagnosticsAndOnboardingAudit17Tests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ relativePath: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    /// AUDIT-17: helper userspace connections have no RSD address/port; showing blank
    /// "RSD address: " and "Port: 0" is misleading.
    func testHelperUserspaceConnectionShowsNoRSDEndpoint() {
        let helper = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil,
            processId: 4242, channel: .helperUserspace, deviceId: "00008110-001A2B3C4D5E6F70"
        )
        XCTAssertFalse(helper.exposesRSDEndpoint)
        XCTAssertNil(TunnelEndpointLines(helper))
        let invalidRSD = TunnelInfo(rsdAddress: "   ", rsdPort: 0, mode: .wifi, interface: nil, processId: nil)
        XCTAssertNil(TunnelEndpointLines(invalidRSD))
    }

    /// AUDIT-17 / PR #18 review: Diagnostics renders a single Install pymobiledevice3 action
    /// guarded against active sessions and concurrent Diagnostics runs, without flipping
    /// `showsRepairView = true` when an optional lock-drift rebuild fails.
    @MainActor
    func testDiagnosticsViewProvidesReachableInstallButtonForLockDrift() async {
        // Pure policy: offer once when any result requests rebuild; block while active session or rebuilding.
        let nonRebuild = DiagnosticResult(name: "Python", status: .success, message: "ok", recoveryAction: nil)
        let drift = DiagnosticResult(name: "Tested lock", status: .warning, message: "diff", recoveryAction: "rebuild", offersRuntimeRebuild: true)
        XCTAssertFalse(DiagnosticsRebuildPolicy.isRebuildAvailable(results: [nonRebuild]))
        XCTAssertTrue(DiagnosticsRebuildPolicy.isRebuildAvailable(results: [nonRebuild, drift]))
        XCTAssertNil(DiagnosticsRebuildPolicy.disabledReason(isRebuilding: false, sessionActive: false))
        XCTAssertNotNil(DiagnosticsRebuildPolicy.disabledReason(isRebuilding: true, sessionActive: false))
        let sessionReason = DiagnosticsRebuildPolicy.disabledReason(isRebuilding: false, sessionActive: true)
        XCTAssertTrue(sessionReason?.contains("Stop") == true, sessionReason ?? "nil")

        // Both DiagnosticsView and DiagnosticsSheet default-observe the shared singleton instance.
        XCTAssertTrue(DiagnosticsView().rebuilder === DiagnosticsRuntimeRebuilder.shared,
                      "DiagnosticsView must observe DiagnosticsRuntimeRebuilder.shared by default")
        XCTAssertTrue(DiagnosticsSheet().rebuilder === DiagnosticsRuntimeRebuilder.shared,
                      "DiagnosticsSheet must observe DiagnosticsRuntimeRebuilder.shared by default")

        // Behavioral check on a dedicated rebuilder instance (isolated from .shared): a failed
        // optional rebuild delegates to DependencyValidator.rebuildRuntimeFromTestedLock, preserves
        // a usable runtime (showsRepairView stays false), and reports the error inline.
        let failingValidator = DependencyValidator(
            check: { [] },
            rebuild: { throw DependencyValidator.installerError("offline") }
        )
        await failingValidator.validateAll()
        XCTAssertFalse(failingValidator.showsRepairView)
        let rebuilder = DiagnosticsRuntimeRebuilder()
        let failedOutcome = await rebuilder.rebuild(validator: failingValidator)
        XCTAssertEqual(failedOutcome?.succeeded, false)
        XCTAssertTrue(failedOutcome?.errorMessage?.contains("offline") == true, failedOutcome?.errorMessage ?? "nil")
        XCTAssertTrue(rebuilder.errorMessage?.contains("offline") == true, rebuilder.errorMessage ?? "nil")
        XCTAssertFalse(rebuilder.isRebuilding)
        XCTAssertFalse(failingValidator.showsRepairView, "failed optional lock-drift rebuild must not swap the main UI to the repair view")

        // Single-flight through DependencyValidator: while Diagnostics rebuild runs,
        // isChangingRuntime is true, validateAll() is suppressed, ManagedRuntimeChangeGate refuses
        // sessions, and a concurrent rebuild or Install returns nil without running twice.
        var rebuildExecutions = 0
        var validationChecks = 0
        var resumeRebuild: CheckedContinuation<String, Error>?
        let guardedValidator = DependencyValidator(
            check: { validationChecks += 1; return [] },
            rebuild: {
                rebuildExecutions += 1
                return try await withCheckedThrowingContinuation { continuation in
                    resumeRebuild = continuation
                }
            }
        )
        let previousValidator = ManagedRuntimeChangeGate.validator
        ManagedRuntimeChangeGate.validator = { guardedValidator }
        defer { ManagedRuntimeChangeGate.validator = previousValidator }

        let firstTask = Task { await rebuilder.rebuild(validator: guardedValidator) }
        let deadline = Date().addingTimeInterval(2)
        while !rebuilder.isRebuilding || resumeRebuild == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        guard let continuation = resumeRebuild else {
            firstTask.cancel()
            XCTFail("first rebuild never reached its suspension point")
            return
        }
        var resumed = false
        defer {
            if !resumed {
                continuation.resume(returning: "cancelled")
            }
        }
        XCTAssertTrue(rebuilder.isRebuilding, "rebuilder must publish active state while rebuild runs")
        XCTAssertTrue(guardedValidator.isChangingRuntime, "Diagnostics rebuild must run inside DependencyValidator.isChangingRuntime")
        XCTAssertEqual(ManagedRuntimeChangeGate.refusal("DiagnosticsTest"), ManagedRuntimeChangeGate.refusalMessage)
        await guardedValidator.validateAll()
        XCTAssertEqual(validationChecks, 0, "validateAll() must be suppressed during Diagnostics rebuild")

        let duplicateOutcome = await rebuilder.rebuild(validator: guardedValidator)
        XCTAssertNil(duplicateOutcome, "second concurrent rebuild must be refused while first rebuild is active")
        resumed = true
        continuation.resume(returning: "ok")
        let firstOutcome = await firstTask.value
        XCTAssertEqual(firstOutcome?.succeeded, true)
        XCTAssertEqual(rebuildExecutions, 1, "only one rebuild may execute across concurrent triggers")
        XCTAssertEqual(validationChecks, 1, "only the rebuild's own post-rebuild validation ran")
        XCTAssertFalse(rebuilder.isRebuilding)
        XCTAssertFalse(guardedValidator.isChangingRuntime)
        XCTAssertEqual(rebuilder.completedRebuildCount, 2)

        // When DependencyValidator itself is already changing the runtime (e.g. Install in flight),
        // a second rebuilder call returns nil without executing a rebuild.
        var resumeInstall: CheckedContinuation<String, Error>?
        let busyValidator = DependencyValidator(
            check: { [] },
            rebuild: {
                rebuildExecutions += 1
                return try await withCheckedThrowingContinuation { continuation in
                    resumeInstall = continuation
                }
            }
        )
        let installTask = Task { await busyValidator.installLatestPymobiledevice3() }
        let installDeadline = Date().addingTimeInterval(2)
        while resumeInstall == nil, Date() < installDeadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        guard let installContinuation = resumeInstall else {
            installTask.cancel()
            XCTFail("installLatestPymobiledevice3 never reached its suspension point")
            return
        }
        let blockedByValidator = await rebuilder.rebuild(validator: busyValidator)
        XCTAssertNil(blockedByValidator, "rebuild must return nil while DependencyValidator is already changing the runtime")
        installContinuation.resume(returning: "ok")
        await installTask.value
        XCTAssertEqual(rebuildExecutions, 2)

        // Mounted wiring & documentation checks.
        let view = Self.source("PathChanger/UI/DiagnosticsView.swift")
        XCTAssertTrue(view.contains("DiagnosticsRebuildPolicy.isRebuildAvailable(results: results)"),
                      "DiagnosticsView must render a single rebuild action banner instead of per-row duplicates")
        XCTAssertEqual(view.components(separatedBy: "\"diagnostics.installPymobiledevice3\"").count - 1, 1,
                       "diagnostics.installPymobiledevice3 must appear once in DiagnosticsView")
        XCTAssertTrue(view.contains(".disabled(isRunning || isAnyInstallActive)"),
                      "Run Diagnostics must stay disabled while a runtime rebuild is in progress")
        XCTAssertTrue(view.contains("tunnel.state.isActive"),
                      "Diagnostics rebuild must guard against an active tunnel session")
        XCTAssertTrue(view.contains("@ObservedObject var rebuilder: DiagnosticsRuntimeRebuilder = .shared"),
                      "DiagnosticsView and DiagnosticsSheet must observe shared DiagnosticsRuntimeRebuilder across sheet lifecycles")
        XCTAssertFalse(view.contains("@State private var isRebuildingRuntime"),
                       "rebuild state must not be sheet-local @State")
        XCTAssertTrue(view.contains(".interactiveDismissDisabled(isAnyInstallActive)"),
                      "DiagnosticsSheet must block interactive dismissal while a managed runtime rebuild is active")
        let sheetTail = view.components(separatedBy: "struct DiagnosticsSheet: View {").dropFirst().first ?? ""
        XCTAssertTrue(sheetTail.contains(".disabled(isAnyInstallActive)"),
                      "DiagnosticsSheet close button must be disabled while a managed runtime rebuild is active")
        XCTAssertTrue(view.contains("rebuilder.rebuild("),
                      "DiagnosticsView must run staged rebuild via shared DiagnosticsRuntimeRebuilder")
        XCTAssertFalse(view.contains("dependencyValidator.installLatestPymobiledevice3()"),
                       "DiagnosticsView must not call installLatestPymobiledevice3() directly (its catch forces showsRepairView = true)")

        let onboarding = Self.source("PathChanger/UI/OnboardingView.swift")
        XCTAssertFalse(onboarding.contains("minPymobiledevice3Version"),
                       "OnboardingView must not hardcode the minimum floor as a version placeholder")
        XCTAssertTrue(onboarding.contains("evaluatePymobiledevice3Probe("),
                      "OnboardingViewModel.checkDependencies must decode the real capability probe version")
        XCTAssertTrue(onboarding.contains("SystemDiagnostics.evaluateCapabilityProbeOutput("),
                      "OnboardingView must share probe decoding and capability validation with SystemDiagnostics")
        XCTAssertTrue(onboarding.contains("dependenciesPrimaryButtonTitle"),
                      "OnboardingView dependencies step must switch button label to Next when dependencies are met")

        let pmd3Updates = Self.source("docs/pymobiledevice3-updates.md")
        XCTAssertTrue(pmd3Updates.contains("press **Install pymobiledevice3** in Diagnostics"),
                      "docs/pymobiledevice3-updates.md must document the Diagnostics Install pymobiledevice3 button")
    }

    /// AUDIT-17 + BL-036: Onboarding must report the real detected pymobiledevice3 version from
    /// the capability probe rather than hardcoding the 11.12.5 minimum floor placeholder,
    /// and label the dependencies button via localized Next / Continue Anyway.
    @MainActor
    func testOnboardingReportsRealPymobiledevice3VersionAndNextButtonWhenDepsMet() throws {
        let viewModel = OnboardingViewModel()
        let caps = PythonPathResolver.requiredPymobiledevice3Capabilities.sorted()
            .map { "\"\($0)\"" }.joined(separator: ",")
        let validProbe = BoundedSeparatedProcessResult(
            termination: .exited(0),
            stdout: "{\"version\":\"11.49.1\",\"capabilities\":[\(caps)]}\n",
            stderr: ""
        )
        let parsed = OnboardingViewModel.evaluatePymobiledevice3Probe(validProbe)
        XCTAssertTrue(parsed.installed)
        XCTAssertEqual(parsed.version, "11.49.1")
        XCTAssertTrue(parsed.valid)
        XCTAssertFalse(parsed.capabilitiesMissing)

        let missingCap = BoundedSeparatedProcessResult(
            termination: .exited(0),
            stdout: "{\"version\":\"11.49.1\",\"capabilities\":[\"dvt_provider\"]}\n",
            stderr: ""
        )
        let partial = OnboardingViewModel.evaluatePymobiledevice3Probe(missingCap)
        XCTAssertTrue(partial.installed)
        XCTAssertEqual(partial.version, "11.49.1")
        XCTAssertFalse(partial.valid)
        XCTAssertTrue(partial.capabilitiesMissing)

        let missingCapCard = DependencyCard(
            title: "pymobiledevice3", installed: partial.installed, valid: partial.valid,
            version: partial.version, capabilitiesMissing: partial.capabilitiesMissing,
            installCommand: nil, onInstall: nil
        )
        XCTAssertEqual(
            missingCapCard.statusText,
            NSLocalizedString("onboarding.dependency.capabilitiesMissing", comment: "")
        )
        XCTAssertNotEqual(
            missingCapCard.statusText,
            NSLocalizedString("onboarding.dependency.versionTooOld", comment: ""),
            "missing capabilities on a current version must not be labeled Version too old"
        )
        let oldPythonCard = DependencyCard(
            title: "Python", installed: true, valid: false, version: "3.11.0",
            installCommand: nil, onInstall: nil
        )
        XCTAssertEqual(
            oldPythonCard.statusText,
            NSLocalizedString("onboarding.dependency.versionTooOld", comment: "")
        )

        let failed = BoundedSeparatedProcessResult(termination: .exited(1), stdout: "", stderr: "ModuleNotFoundError")
        let absent = OnboardingViewModel.evaluatePymobiledevice3Probe(failed)
        XCTAssertFalse(absent.installed)
        XCTAssertNil(absent.version)
        XCTAssertFalse(absent.valid)
        XCTAssertFalse(absent.capabilitiesMissing)

        XCTAssertEqual(viewModel.dependenciesPrimaryButtonTitle, L10n.text("onboarding.continueAnyway", "Continue Anyway"))
        viewModel.dependencyResult = DependencyCheckResult(
            python3Installed: true, pythonVersion: "Python 3.13.14",
            pymobiledevice3Installed: true, pymobiledevice3Version: "11.49.1",
            pythonVersionValid: true, pymobiledevice3VersionValid: true
        )
        XCTAssertEqual(viewModel.dependenciesPrimaryButtonTitle, L10n.text("onboarding.next", "Next"))
    }

    /// PR #24 handoff (PR #18 review threads 4972063129 & 4972079486): DiagnosticsRuntimeRebuilder
    /// must delegate to `DependencyValidator.rebuildRuntimeFromTestedLock(onProgress:)` so every
    /// rebuild shares one single-flight state with Install, suppresses `validateAll()`, and engages
    /// `ManagedRuntimeChangeGate`, whose refusal text must be localized in en and ja.
    @MainActor
    func testDiagnosticsRebuildHandoffWiringAndRefusalLocalization() {
        let view = Self.source("PathChanger/UI/DiagnosticsView.swift")
        XCTAssertTrue(
            view.contains("validator.rebuildRuntimeFromTestedLock("),
            "DiagnosticsRuntimeRebuilder must call validator.rebuildRuntimeFromTestedLock(onProgress:)"
        )
        XCTAssertFalse(
            view.contains("DependencyValidator.stagedManagedRuntimeRebuild("),
            "DiagnosticsView must not bypass DependencyValidator by calling stagedManagedRuntimeRebuild directly"
        )
        XCTAssertFalse(
            view.contains("validator.validationStatus != .installing"),
            "DiagnosticsRuntimeRebuilder must rely on validator.rebuildRuntimeFromTestedLock single-flight instead of its own validationStatus guard"
        )

        let validatorSource = Self.source("PathChanger/Core/DependencyValidator.swift")
        XCTAssertTrue(
            validatorSource.contains(#"L10n.text("runtime.rebuild.refusal""#),
            "ManagedRuntimeChangeGate.refusalMessage must be localized via L10n.text"
        )
        let englishStrings = Self.source("PathChanger/Resources/en.lproj/Localizable.strings")
        let japaneseStrings = Self.source("PathChanger/Resources/ja.lproj/Localizable.strings")
        XCTAssertTrue(englishStrings.contains(#""runtime.rebuild.refusal" ="#), "en Localizable.strings missing runtime.rebuild.refusal")
        XCTAssertTrue(japaneseStrings.contains(#""runtime.rebuild.refusal" ="#), "ja Localizable.strings missing runtime.rebuild.refusal")
    }
}
