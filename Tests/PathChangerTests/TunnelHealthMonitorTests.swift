//
//  TunnelHealthMonitorTests.swift
//  PathChangerTests
//
//  Tests that tunnel health checks probe the RSD endpoint, not just the process.
//
//  A --native pymobiledevice3 tunnel process stays alive after the underlying
//  Apple/remotepairingd tunnel dies (phone locked, Wi-Fi dropped); these tests lock
//  the contract that an unreachable RSD endpoint counts exactly like a failed
//  process-liveness check, and that tunnels without usable RSD info keep the
//  process-based verdict.
//

import Network
import XCTest
@testable import PathChanger

@MainActor
final class TunnelHealthMonitorTests: XCTestCase {

    var monitor: TunnelHealthMonitor!
    fileprivate var prober: FakeTunnelEndpointProber!

    private let rsdHost = "fd00::1"
    private let rsdPort = 58783

    override func setUpWithError() throws {
        try super.setUpWithError()
        monitor = TunnelHealthMonitor()
        prober = FakeTunnelEndpointProber()
        monitor.endpointProber = prober
    }

    override func tearDownWithError() throws {
        // Restore the shared singleton deterministically for the suites that follow
        // (notably TunneldManagerTests, which drives the same singleton): reset the
        // state machine to idle and clear the tunnel info this harness installed.
        // The real stopTunnel()'s async side effects can outlive the test and bleed
        // into the next suite.
        let mirror = Mirror(reflecting: TunneldManager.shared as TunneldManager)
        if let stateMachine = mirror.children.first(where: { $0.label == "stateMachine" })?.value as? TunnelStateMachine {
            #if DEBUG
            stateMachine.testModeEnabled = true
            defer { stateMachine.testModeEnabled = false }
            #endif
            stateMachine.reset()
        }
        // The connectionEstablished action started the shared manager's OWN monitor;
        // stop it and clear its failure residue so later suites (TunneldManagerTests)
        // start from a clean monitor, not one already at the failure threshold.
        if let sharedMonitor = mirror.children.first(where: { $0.label == "healthMonitor" })?.value as? TunnelHealthMonitor {
            sharedMonitor.stopMonitoring()
            sharedMonitor.resetMetrics()
        }
        TunneldManager.shared.tunnelInfo = nil
        monitor.stopMonitoring()
        monitor = nil
        prober = nil
        try super.tearDownWithError()
    }

    // MARK: - Shared Manager Harness

    /// Puts the shared TunneldManager into `.running` with `info` without launching or
    /// elevating anything — the same Mirror pattern TunneldManagerTests uses to drive
    /// the real state machine.
    private func makeSharedTunnelRunning(with info: TunnelInfo) {
        let mirror = Mirror(reflecting: TunneldManager.shared as TunneldManager)
        guard let stateMachine = mirror.children.first(where: { $0.label == "stateMachine" })?.value
            as? TunnelStateMachine else {
            return XCTFail("could not access TunneldManager's state machine")
        }

        stateMachine.reset()
        #if DEBUG
        stateMachine.testModeEnabled = true
        defer { stateMachine.testModeEnabled = false }
        #endif
        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.connectionEstablished(info: info))

        // Set immediately so the monitor under test observes the info even before the
        // RunLoop-delivered state sync lands; the sync writes the same context value.
        TunneldManager.shared.tunnelInfo = info
    }

    /// Lets the RunLoop-delivered state sync land (`TunneldManager.state` updates via a
    /// RunLoop.main Combine subscription) and asserts the harness took effect.
    private func settleSharedManagerSync(expect info: TunnelInfo) async throws {
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(TunneldManager.shared.isRunning, "harness: shared manager should be running")
        XCTAssertEqual(TunneldManager.shared.tunnelInfo, info, "harness: shared tunnelInfo should match the test info")
    }

    private func usableTunnelInfo(processId: Int32?) -> TunnelInfo {
        TunnelInfo(
            rsdAddress: rsdHost,
            rsdPort: rsdPort,
            mode: .wifi,
            interface: "utun9",
            processId: processId
        )
    }

    // MARK: - Endpoint Probe Tests

    func testSuccessfulEndpointProbeIsCadenceBounded() async throws {
        // A probe success answers a full TCP handshake; the very next 2 s check must not
        // open another socket for it. Failures (other tests) still probe every check.
        // PID nil keeps the check off /bin/ps entirely (isRunning guard only), so the
        // test stays independent of process-spawn pressure in the full-suite run.
        let info = usableTunnelInfo(processId: nil)
        makeSharedTunnelRunning(with: info)
        prober.result = true
        try await settleSharedManagerSync(expect: info)

        await monitor.performHealthCheck()
        await monitor.performHealthCheck()
        await monitor.performHealthCheck()

        XCTAssertEqual(prober.probes.count, 1, "a successful endpoint probe must bound re-probing")
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 0)
    }

    func testUnreachableEndpointFiresFailureHandlerAtThreshold() async throws {
        makeSharedTunnelRunning(with: usableTunnelInfo(processId: nil))
        prober.result = false
        try await settleSharedManagerSync(expect: usableTunnelInfo(processId: nil))

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        // Below the threshold the monitor degrades but does not notify.
        for _ in 0..<(monitor.maxConsecutiveFailures - 1) {
            await monitor.performHealthCheck()
        }

        if case .degraded = monitor.healthStatus {} else {
            XCTFail("expected degraded below threshold, got \(monitor.healthStatus)")
        }
        XCTAssertEqual(failureCount, 0)

        // The next unreachable endpoint crosses the threshold: same treatment as a
        // failed process-liveness check.
        await monitor.performHealthCheck()

        if case .critical = monitor.healthStatus {} else {
            XCTFail("expected critical at threshold, got \(monitor.healthStatus)")
        }
        XCTAssertEqual(failureCount, 1)
        XCTAssertEqual(monitor.metrics.consecutiveFailures, monitor.maxConsecutiveFailures)

        // The endpoint prober ran once per check against the tunnel's RSD address.
        XCTAssertEqual(prober.probes.count, monitor.maxConsecutiveFailures)
        XCTAssertEqual(prober.probes.first?.host, rsdHost)
        XCTAssertEqual(prober.probes.first?.port, rsdPort)
    }

    // MARK: - Liveness and Ownership

    func testHelperConnectionHealthUsesTheHelperProbeNotAnRSDSocket() async throws {
        // The helper's userspace tunnel has no OS-reachable RSD address; its health is
        // the helper's own bounded DVT probe (Option A, 2026-11-01).
        let info = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: nil,
            channel: .helperUserspace, deviceId: "00000000-0000000000000002"
        )
        makeSharedTunnelRunning(with: info)
        try await settleSharedManagerSync(expect: info)
        var probes: [String] = []
        var alive = true
        monitor.helperConnectionProbe = { probed in
            probes.append(probed.deviceId ?? "")
            return alive
        }
        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        await monitor.performHealthCheck()
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 0)

        alive = false
        for _ in 0..<monitor.maxConsecutiveFailures {
            await monitor.performHealthCheck()
        }

        XCTAssertEqual(failureCount, 1)
        XCTAssertEqual(probes.count, 1 + monitor.maxConsecutiveFailures)
        XCTAssertTrue(prober.probes.isEmpty, "no TCP probe for an in-process tunnel")
    }

    func testProcessLivenessUsesNonBlockingSignalCheck() {
        // kill(pid, 0): no /bin/ps spawn on the main actor every 2 s.
        XCTAssertTrue(TunnelHealthMonitor.isProcessAlive(pid: getpid()))
        XCTAssertFalse(TunnelHealthMonitor.isProcessAlive(pid: Int32.max))
        // launchd is root-owned: EPERM still means alive.
        XCTAssertTrue(TunnelHealthMonitor.isProcessAlive(pid: 1))
    }

    func testDeviceStateManagerDoesNotRunASecondHealthMonitor() {
        // TunneldManager's monitor is the only one wired to the state machine. A second,
        // handler-less monitor doubled every probe and could never change state.
        let deviceManager = DeviceManager(startBackgroundServices: false)
        deviceManager.stopAutoRefresh()
        let manager = DeviceStateManager(deviceManager: deviceManager, startBackgroundServices: false)

        let monitors = Mirror(reflecting: manager).children.filter { $0.value is TunnelHealthMonitor }
        XCTAssertTrue(monitors.isEmpty, "DeviceStateManager must not own a TunnelHealthMonitor")
    }

    func testEndpointProbeRejectsOutOfRangePortWithoutTrapping() async {
        // UInt16(port) trapped on a corrupt RSD port (>65535 or negative); the
        // checked conversion refuses it as unreachable before any socket opens.
        let prober = NWConnectionEndpointProber()
        let high = await prober.isReachable(host: "127.0.0.1", port: 70_000, timeoutSeconds: 0.05)
        let negative = await prober.isReachable(host: "127.0.0.1", port: -1, timeoutSeconds: 0.05)
        XCTAssertFalse(high)
        XCTAssertFalse(negative)
    }

    func testReachableEndpointKeepsStatusHealthy() async throws {
        makeSharedTunnelRunning(with: usableTunnelInfo(processId: nil))
        prober.result = true
        try await settleSharedManagerSync(expect: usableTunnelInfo(processId: nil))

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        await monitor.performHealthCheck()
        await monitor.performHealthCheck()
        await monitor.performHealthCheck()

        XCTAssertEqual(monitor.healthStatus, .healthy)
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 0)
        XCTAssertEqual(failureCount, 0)

        // Success-cadence contract: the first healthy probe answers the handshake; the
        // immediate follow-up checks must not open further sockets for a healthy endpoint.
        XCTAssertEqual(prober.probes.count, 1)
        XCTAssertEqual(prober.probes.first?.host, rsdHost)
        XCTAssertEqual(prober.probes.first?.port, rsdPort)
    }

    func testReachableEndpointResetsConsecutiveFailures() async throws {
        makeSharedTunnelRunning(with: usableTunnelInfo(processId: nil))
        try await settleSharedManagerSync(expect: usableTunnelInfo(processId: nil))

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        prober.result = false
        await monitor.performHealthCheck()
        await monitor.performHealthCheck()
        if case .degraded = monitor.healthStatus {} else {
            XCTFail("expected degraded during failures, got \(monitor.healthStatus)")
        }

        prober.result = true
        await monitor.performHealthCheck()

        XCTAssertEqual(monitor.healthStatus, .healthy)
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 0)
        XCTAssertEqual(failureCount, 0)
    }

    func testNoUsableRSDInfoFallsBackToProcessLiveness() async throws {
        // A manufactured placeholder endpoint (port 0, per the TunnelInfo.isUsable
        // contract) carries no usable RSD: the check must stay on process liveness and
        // never consult the endpoint prober. This test's own PID is a live process.
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let info = TunnelInfo(
            rsdAddress: "127.0.0.1",
            rsdPort: 0,
            mode: .wifi,
            interface: nil,
            processId: ownPid
        )
        makeSharedTunnelRunning(with: info)
        prober.result = false  // would fail the check if the prober were consulted
        try await settleSharedManagerSync(expect: info)

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        await monitor.performHealthCheck()

        // The verdict must come from process liveness, never the endpoint prober. Latency
        // of the ps check is machine-load-dependent (observed 65 ms > the 50 ms degraded
        // threshold), so accept healthy or latency-degraded — but never critical/disconnected.
        switch monitor.healthStatus {
        case .healthy, .degraded:
            break
        case .critical, .disconnected:
            XCTFail("process liveness is satisfied; status must not be \(monitor.healthStatus)")
        }
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 0)
        XCTAssertEqual(failureCount, 0)
        XCTAssertTrue(prober.probes.isEmpty, "endpoint prober must not run without usable RSD info")
    }

    func testMissingTunnelInfoIsUnhealthyWithoutProbing() async throws {
        makeSharedTunnelRunning(with: usableTunnelInfo(processId: nil))
        prober.result = true
        try await settleSharedManagerSync(expect: usableTunnelInfo(processId: nil))
        TunneldManager.shared.tunnelInfo = nil

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }

        await monitor.performHealthCheck()

        if case .degraded = monitor.healthStatus {} else {
            XCTFail("expected degraded without tunnel info, got \(monitor.healthStatus)")
        }
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 1)
        XCTAssertEqual(failureCount, 0)
        XCTAssertTrue(prober.probes.isEmpty)
    }

    func testDeadProcessWithUsableEndpointShortCircuitsBeforeProbing() async throws {
        // Int32.max cannot exist, so the process-liveness check fails first; even a
        // reachable endpoint cannot revive a dead process.
        makeSharedTunnelRunning(with: usableTunnelInfo(processId: Int32.max))
        prober.result = true
        try await settleSharedManagerSync(expect: usableTunnelInfo(processId: Int32.max))

        await monitor.performHealthCheck()

        if case .degraded = monitor.healthStatus {} else {
            XCTFail("expected degraded for a dead process, got \(monitor.healthStatus)")
        }
        XCTAssertEqual(monitor.metrics.consecutiveFailures, 1)
        XCTAssertTrue(prober.probes.isEmpty, "dead process must short-circuit before the endpoint probe")
    }

    func testStopMonitoringDuringSuspendedProbeDoesNotOverwriteDisconnectedOrFireFailureHandler() async throws {
        let info = usableTunnelInfo(processId: getpid())
        makeSharedTunnelRunning(with: info)
        try await settleSharedManagerSync(expect: info)

        let started = expectation(description: "pending probe started")
        let pending = PendingEndpointProbeConnection(onStart: { started.fulfill() })

        var failureCount = 0
        monitor.setFailureNotificationHandler { failureCount += 1 }
        // Prime failures to maxConsecutiveFailures - 1 through real failed checks so a
        // bogus cancelled-probe failure would immediately escalate to .critical and invoke onFailureDetected.
        prober.result = false
        for _ in 0..<(monitor.maxConsecutiveFailures - 1) {
            await monitor.performHealthCheck()
        }
        monitor.endpointProber = NWConnectionEndpointProber(makeConnection: { _, _ in pending })

        monitor.startMonitoring()
        await fulfillment(of: [started], timeout: 2.0)

        monitor.stopMonitoring()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(monitor.healthStatus, .disconnected, "stopMonitoring must remain .disconnected when cancelling an in-flight probe")
        XCTAssertEqual(monitor.metrics.consecutiveFailures, monitor.maxConsecutiveFailures - 1,
                       "cancelled probe must not record an extra failure")
        XCTAssertEqual(failureCount, 0, "cancelled probe after stopMonitoring must not trigger failure handler")
        XCTAssertTrue(pending.wasCancelled, "stopMonitoring must cancel the pending endpoint connection")
    }
}

/// Controllable endpoint probe connection confined to `NWConnectionEndpointProber.probeQueue`.
private final class PendingEndpointProbeConnection: EndpointProbeConnection, @unchecked Sendable {
    var onStateUpdate: ((NWConnection.State) -> Void)?
    private let onStart: @Sendable () -> Void
    private let lock = NSLock()
    private var cancelled = false

    init(onStart: @escaping @Sendable () -> Void) {
        self.onStart = onStart
    }

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    func start(on queue: DispatchQueue) {
        onStart()
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

/// Records endpoint probes and returns a canned verdict.
private final class FakeTunnelEndpointProber: TunnelEndpointProbing {
    var result = true
    private(set) var probes: [(host: String, port: Int, timeoutSeconds: Double)] = []

    func isReachable(host: String, port: Int, timeoutSeconds: Double) async -> Bool {
        probes.append((host, port, timeoutSeconds))
        return result
    }
}

/// BL-022 / AUDIT-19: CWD bridge fallback behind `#if DEBUG`, coalesced concurrent
/// `PersistentLocationBridge.start()` callers + runtime hold across other-build replace,
/// `DeviceManager.prepareWiFi` using injected `self.settings`, structured `withTaskGroup`
/// in `discoverUSBDevices`, dead fail-open `checkDeveloperMode` removed, and shared serial
/// queue + Swift Task cancellation handling in `NWConnectionEndpointProber`.
@MainActor
final class Audit19DeviceLayerEdgeCaseTests: XCTestCase {
    func testBridgeScriptPathNeverUsesWorkspaceCWDFallbackInReleaseMode() throws {
        let resolved = PersistentLocationBridge.resolveBridgeScriptPath(
            bundlePath: nil,
            workspacePath: "/tmp/untrusted/scripts/location_bridge.py",
            executablePath: "/Applications/PathChanger.app/Contents/MacOS/PathChanger",
            allowWorkspaceFallback: false,
            fileExists: { path in path == "/tmp/untrusted/scripts/location_bridge.py" }
        )
        XCTAssertNil(resolved, "Release builds must never fall back to CWD-relative scripts/location_bridge.py")

        let debugResolved = PersistentLocationBridge.resolveBridgeScriptPath(
            bundlePath: nil,
            workspacePath: "/tmp/dev/scripts/location_bridge.py",
            executablePath: nil,
            allowWorkspaceFallback: true,
            fileExists: { path in path == "/tmp/dev/scripts/location_bridge.py" }
        )
        XCTAssertEqual(debugResolved, "/tmp/dev/scripts/location_bridge.py")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bridgeSource = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/PersistentLocationBridge.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            bridgeSource.contains("let allowWorkspaceFallback = false"),
            "Production #else (Release) branch in PersistentLocationBridge.swift must pass allowWorkspaceFallback = false"
        )
    }

    func testPrepareWiFiWritesLastPreparedDeviceUDIDToInjectedSettings() async throws {
        let suiteName = "com.pathchanger.tests.audit19.preparewifi"
        guard let injected = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to allocate throwaway UserDefaults suite")
        }
        injected.removePersistentDomain(forName: suiteName)
        defer { injected.removePersistentDomain(forName: suiteName) }

        let previousShared = AppPreferences.store.string(forKey: "lastPreparedDeviceUDID")
        let udid = previousShared == "00008130-0011223344556677"
            ? "00000000-0000000000000007"
            : "00008130-0011223344556677"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pathchanger-audit19-pairing-\(UUID().uuidString)", isDirectory: true)
        let recordsDir = tempRoot.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let recordData = try PropertyListSerialization.data(
            fromPropertyList: [RemotePairingRecordStore.peerAltIRKKey: Data(repeating: 7, count: 16)],
            format: .xml,
            options: 0
        )
        try recordData.write(to: recordsDir.appendingPathComponent("remote_\(udid).plist"))
        let store = RemotePairingRecordStore(
            recordsDirectory: recordsDir,
            archiveDirectory: tempRoot.appendingPathComponent("archive", isDirectory: true)
        )

        let manager = DeviceManager(startBackgroundServices: false, settings: injected)
        manager.preparationService = DevicePreparationService(records: store) { _, _ in "" }
        manager.subprocessRunner = { _, arguments, _ in
            if arguments.contains("usbmux") {
                let json = "[{\"UniqueDeviceID\":\"\(udid)\",\"ConnectionType\":\"USB\",\"DeviceName\":\"Test iPhone\"}]"
                return BoundedSeparatedProcessResult(termination: .exited(0), stdout: json, stderr: "")
            }
            return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "{}", stderr: "")
        }
        await manager.refreshTransportAvailability(browseBonjour: { _, _ in false })
        let device = Device(
            id: udid, displayName: "Test iPhone", connectionType: .usb,
            productType: "iPhone17,1", productVersion: "18.2", deviceName: "Test iPhone"
        )
        try await manager.prepareWiFi(for: device)

        XCTAssertEqual(injected.string(forKey: "lastPreparedDeviceUDID"), udid,
                       "prepareWiFi must record lastPreparedDeviceUDID in injected self.settings")
        XCTAssertEqual(AppPreferences.store.string(forKey: "lastPreparedDeviceUDID"), previousShared,
                       "prepareWiFi must leave global AppPreferences.store untouched when injected settings differ")
    }

    func testNWConnectionEndpointProberHonorsImmediateTaskCancellationAndSharesQueue() async throws {
        let started = expectation(description: "pending probe started on shared queue")
        let pending = PendingEndpointProbeConnection(onStart: { started.fulfill() })
        let prober = NWConnectionEndpointProber(makeConnection: { _, _ in pending })
        let start = ContinuousClock.now
        let task = Task {
            await prober.isReachable(host: "127.0.0.1", port: 65000, timeoutSeconds: 10.0)
        }
        await fulfillment(of: [started], timeout: 2.0)
        task.cancel()
        let reachable = await task.value
        let elapsed = start.duration(to: ContinuousClock.now)
        XCTAssertFalse(reachable)
        XCTAssertTrue(pending.wasCancelled, "Cancelling the probe task must cancel the pending connection")
        XCTAssertLessThan(elapsed, .seconds(2), "Cancelled NWConnectionEndpointProber must return promptly")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let healthSource = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/TunnelHealthMonitor.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            healthSource.contains("private static let probeQueue = DispatchQueue"),
            "NWConnectionEndpointProber must reuse one shared serial DispatchQueue"
        )
        XCTAssertTrue(
            healthSource.contains("withTaskCancellationHandler"),
            "NWConnectionEndpointProber must cancel NWConnection via withTaskCancellationHandler"
        )
    }

    func testCancelledUSBRefreshDoesNotCommitGenericBaseDevicesOverEnrichedSnapshot() async throws {
        let suiteName = "com.pathchanger.tests.audit19.cancelledrefresh"
        guard let injected = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to allocate throwaway UserDefaults suite")
        }
        injected.removePersistentDomain(forName: suiteName)
        defer { injected.removePersistentDomain(forName: suiteName) }

        let udid = "00008130-0011223344556677"
        let manager = DeviceManager(startBackgroundServices: false, settings: injected)
        manager.connectionMode = .usb
        let enriched = Device(
            id: udid, displayName: "Enriched iPhone 16 Pro", connectionType: .usb,
            productType: "iPhone17,1", productVersion: "18.2", deviceName: "Enriched iPhone 16 Pro"
        )
        manager.devices = [enriched]
        manager.selectedDevice = enriched

        let lockdownEntered = expectation(description: "lockdown info started")
        manager.subprocessRunner = { _, arguments, _ in
            if arguments.contains("usbmux") {
                let json = "[{\"UniqueDeviceID\":\"\(udid)\",\"ConnectionType\":\"USB\"}]"
                return BoundedSeparatedProcessResult(termination: .exited(0), stdout: json, stderr: "")
            }
            if arguments.contains("lockdown") {
                lockdownEntered.fulfill()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return BoundedSeparatedProcessResult(termination: .cancelled, stdout: "", stderr: "")
            }
            return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "[]", stderr: "")
        }

        let refreshTask = Task { await manager.refreshDevices() }
        await fulfillment(of: [lockdownEntered], timeout: 2.0)
        refreshTask.cancel()
        await refreshTask.value

        XCTAssertEqual(manager.devices.first?.displayName, "Enriched iPhone 16 Pro",
                       "Cancelled USB refresh must not overwrite enriched snapshot with generic base device rows")
        XCTAssertNil(manager.lastError, "Cancelled refresh must not surface a spurious discovery error")
    }

    func testDeviceManagerDiscoveryUsesTaskGroupAndRemovesDeadCheckDeveloperMode() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let deviceSource = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/DeviceManager.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            deviceSource.contains("func checkDeveloperMode("),
            "Dead fail-open checkDeveloperMode(for:) should be removed"
        )
        guard let start = deviceSource.range(of: "private func discoverUSBDevices"),
              let end = deviceSource.range(of: "private func fetchUSBDeviceInfo", range: start.lowerBound..<deviceSource.endIndex) else {
            return XCTFail("Could not locate discoverUSBDevices in DeviceManager.swift")
        }
        let body = String(deviceSource[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("withTaskGroup"), "discoverUSBDevices must use structured withTaskGroup")
        XCTAssertFalse(body.contains("var fetchTasks:"), "discoverUSBDevices must not spawn unstructured fetchTasks")
    }

    func testPersistentBridgeHoldsRuntimeDuringConnectOrLaunch() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let bridgeSource = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/PersistentLocationBridge.swift"),
            encoding: .utf8
        )
        guard let fnStart = bridgeSource.range(of: "func start(replacingHelperFromAnotherBuild: Bool) async throws"),
              let fnEnd = bridgeSource.range(of: "func stop() async", range: fnStart.lowerBound..<bridgeSource.endIndex) else {
            return XCTFail("Could not locate start(replacingHelperFromAnotherBuild:) in PersistentLocationBridge.swift")
        }
        let body = String(bridgeSource[fnStart.lowerBound..<fnEnd.lowerBound])
        XCTAssertTrue(
            body.contains("ManagedRuntimeChangeGate.holdingRuntime"),
            "start() should hold ManagedRuntimeChangeGate across connectOrLaunch (PR #24 Minor 5012857894)"
        )
    }
}
