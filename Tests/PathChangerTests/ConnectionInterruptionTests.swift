import CryptoKit
import XCTest
@testable import PathChanger

@MainActor
final class ConnectionInterruptionTests: XCTestCase {
    private enum Phase: CaseIterable { case beforeAcknowledgement, duringMovement, afterCompletion }
    private struct MatrixCase {
        let mode: LocationMode
        let transport: LocationTransport
        var name: String { "\(mode.rawValue)-\(transport.rawValue)" }
    }
    private let target = LocationCoordinate(latitude: 35.681236, longitude: 139.767125)

    private var cases: [MatrixCase] {
        LocationMode.allCases.flatMap { mode in
            [LocationTransport.usb, .wifi].map { MatrixCase(mode: mode, transport: $0) }
        }
    }

    private func session(_ testCase: MatrixCase, generation: UInt64) -> LocationSessionIdentity {
        LocationSessionIdentity(
            stableDeviceID: "matrix-device",
            transport: testCase.transport,
            endpointClass: testCase.transport == .usb ? .direct : .remoteServiceDiscovery,
            generation: generation
        )
    }

    private func startApply(
        coordinator: LocationSessionCoordinator,
        fake: FakeLocationInjector,
        testCase: MatrixCase
    ) throws -> (LocationApplicationRequest, Task<LocationInjectionReceipt, Error>) {
        coordinator.select(target, mode: testCase.mode)
        let request = try coordinator.beginApplication()
        return (request, Task { try await fake.apply(request) })
    }

    private func releaseAndAccept(
        _ task: Task<LocationInjectionReceipt, Error>,
        session: LocationSessionIdentity,
        coordinator: LocationSessionCoordinator,
        fake: FakeLocationInjector
    ) async throws -> LocationInjectionReceipt {
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        let receipt = try await task.value
        XCTAssertNil(coordinator.accept(receipt))
        return receipt
    }

    func testEveryModeAndTransportPreservesTruthAcrossThreeInterruptionPhases() async throws {
        XCTAssertEqual(cases.count * Phase.allCases.count, 30)
        for testCase in cases {
            for phase in Phase.allCases {
                let fake = FakeLocationInjector()
                let coordinator = LocationSessionCoordinator(injector: fake)
                let first = session(testCase, generation: 1)
                let second = session(testCase, generation: 2)
                coordinator.connectionReady(first)
                let (request, apply) = try startApply(coordinator: coordinator, fake: fake, testCase: testCase)
                await fake.waitUntilApplicationPending()

                if phase == .beforeAcknowledgement {
                    coordinator.connectionLost(reason: "matrix interruption")
                    await fake.releaseNextApplication(session: first)
                    let late = try await apply.value
                    XCTAssertEqual(coordinator.accept(late), .noPendingRequest, testCase.name)
                } else {
                    await fake.releaseNextApplication(session: first)
                    let receipt = try await apply.value
                    XCTAssertNil(coordinator.accept(receipt), testCase.name)
                    coordinator.beginMovement(testCase.mode)
                    if phase == .afterCompletion { coordinator.completeMovement() }
                    coordinator.connectionLost(reason: "matrix interruption")
                    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt, testCase.name)
                }

                XCTAssertEqual(coordinator.state.desiredLocation, target, testCase.name)
                if case .uncertain = coordinator.state.application {} else {
                    XCTFail("Expected uncertainty for \(testCase.name) phase \(phase)")
                }

                coordinator.connectionReady(second)
                let reapplyRequest = try coordinator.beginApplication()
                let reapply = Task { try await fake.apply(reapplyRequest) }
                let recovered = try await releaseAndAccept(
                    reapply,
                    session: second,
                    coordinator: coordinator,
                    fake: fake
                )
                XCTAssertEqual(recovered.sessionGeneration, 2, testCase.name)
                XCTAssertEqual(coordinator.state.desiredLocation, target, testCase.name)
                XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, recovered, testCase.name)
                XCTAssertTrue(coordinator.state.application.isActive, testCase.name)
                let calls = await fake.calls()
                XCTAssertFalse(calls.contains { if case .clear = $0 { true } else { false } }, testCase.name)
                _ = request
            }
        }
    }

    func testMalformedReceiptsFromFakeNeverBecomeActive() async throws {
        enum Fault: CaseIterable { case wrongRequestID, staleEndpoint, staleGeneration, wrongCoordinate }
        for testCase in cases {
            for fault in Fault.allCases {
                let fake = FakeLocationInjector()
                let coordinator = LocationSessionCoordinator(injector: fake)
                let identity = session(testCase, generation: 4)
                coordinator.connectionReady(identity)
                coordinator.select(target, mode: testCase.mode)
                let request = try coordinator.beginApplication()
                let apply = Task { try await fake.apply(request) }
                await fake.waitUntilApplicationPending()
                await fake.releaseNextApplication(
                    session: identity,
                    requestIDOverride: fault == .wrongRequestID ? UUID() : nil,
                    coordinateOverride: fault == .wrongCoordinate ? LocationCoordinate(latitude: 0, longitude: 0) : nil,
                    endpointClassOverride: fault == .staleEndpoint ? (identity.endpointClass == .direct ? .remoteServiceDiscovery : .direct) : nil,
                    generationOverride: fault == .staleGeneration ? identity.generation - 1 : nil
                )
                let receipt = try await apply.value
                let expected: LocationSessionTransitionError
                switch fault {
                case .wrongRequestID, .staleEndpoint: expected = .requestMismatch
                case .staleGeneration: expected = .staleGeneration
                case .wrongCoordinate: expected = .coordinateMismatch
                }
                XCTAssertEqual(coordinator.accept(receipt), expected, "\(testCase.name)-\(fault)")
                XCTAssertFalse(coordinator.state.application.isActive, testCase.name)
                XCTAssertNil(coordinator.state.lastAcknowledgedReceipt, testCase.name)
            }
        }
    }

    func testRejectedApplicationsExposeRateLimitQueueOverflowAndTimeoutTruth() throws {
        let failures = ["rate_limited", "queue_overflow", "timeout"]
        for code in failures {
            let testCase = MatrixCase(mode: .teleport, transport: .usb)
            let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
            coordinator.connectionReady(session(testCase, generation: 1))
            coordinator.select(target, mode: .teleport)
            let request = try coordinator.beginApplication()
            let error = NSError(domain: "MatrixFailure", code: 1, userInfo: [NSLocalizedDescriptionKey: code])
            XCTAssertNil(coordinator.reject(requestID: request.id, error: error))
            XCTAssertFalse(coordinator.state.application.isActive)
            XCTAssertEqual(coordinator.state.desiredLocation, target)
        }
    }

    func testProcessDeathAndSelectedDeviceLossPreserveDesiredWithoutImplicitClear() throws {
        for event in [LocationSessionLossEvent.bridgeTerminated(exitCode: 9), .selectedDeviceLost(stableDeviceID: "matrix-device")] {
            let testCase = MatrixCase(mode: .multiSpot, transport: .wifi)
            let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
            coordinator.connectionReady(session(testCase, generation: 1))
            coordinator.select(target, mode: .multiSpot)
            coordinator.submit(event)
            XCTAssertEqual(coordinator.state.desiredLocation, target)
            XCTAssertFalse(coordinator.state.application.isActive)
        }
    }

    func testFailedExplicitClearRetainsAcknowledgedTruth() async throws {
        let testCase = MatrixCase(mode: .teleport, transport: .usb)
        let fake = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: fake)
        let identity = session(testCase, generation: 1)
        coordinator.connectionReady(identity)
        let (_, apply) = try startApply(coordinator: coordinator, fake: fake, testCase: testCase)
        let receipt = try await releaseAndAccept(apply, session: identity, coordinator: coordinator, fake: fake)
        await fake.setShouldFailClear(true)
        let clearError = await coordinator.clear()
        XCTAssertEqual(clearError, .clearFailed)
        XCTAssertEqual(coordinator.state.desiredLocation, target)
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
    }
    func testRecoveryExhaustionAndSelectedDeviceReplacementRemainTruthful() async throws {
        let strategy = ReconnectionStrategy(maxAttempts: 2, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0)
        for transport in [LocationTransport.usb, .wifi] {
            let testCase = MatrixCase(mode: .twoSpot, transport: transport)
            let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
            let original = session(testCase, generation: 1)
            coordinator.connectionReady(original)
            coordinator.select(target, mode: .twoSpot)
            coordinator.connectionLost(reason: "matrix loss")
            var attempts = 0
            let exhausted = await coordinator.recover(strategy: strategy) { _, _ in
                attempts += 1
                throw NSError(domain: "offline", code: 1)
            }
            XCTAssertEqual(exhausted, .recoveryExhausted, testCase.name)
            XCTAssertEqual(attempts, 2, testCase.name)
            XCTAssertEqual(coordinator.state.desiredLocation, target, testCase.name)
            XCTAssertFalse(coordinator.state.application.isActive, testCase.name)
        }

        let testCase = MatrixCase(mode: .teleport, transport: .usb)
        let replacement = LocationSessionIdentity(stableDeviceID: "replacement-device", transport: .usb, endpointClass: .direct, generation: 2)
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        coordinator.connectionReady(session(testCase, generation: 1))
        coordinator.select(target, mode: .teleport)
        coordinator.connectionLost(reason: "device replaced")
        let mismatch = await coordinator.recover(strategy: ReconnectionStrategy(maxAttempts: 1, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0)) { _, _ in replacement }
        XCTAssertEqual(mismatch, .recoveryExhausted)
        XCTAssertEqual(coordinator.state.desiredLocation, target)
        XCTAssertFalse(coordinator.state.application.isActive)
    }

}

// MARK: - AUDIT-11: the tunnel reconnect has a total budget

private final class BudgetTestDeviceManager: DeviceManager {
    override func refreshDevices() async {}
}

private final class BudgetTestManagedSessionSource: ManagedLocationSessionSource {
    var adoptedHelperID: UUID? { nil }
    var adoptedHelperSessions: [ManagedLocationHelperSession] { [] }
    var hasRecordedHeldSessions: Bool { false }
    var isHelperRunning: Bool { true }
    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        .notConnected("test")
    }
    func start() async throws {}
    func refreshAdoptedHelperSessions() async throws {}
    func shutdownHelper() async throws {}
    func clearLocationOverDeviceConnection(_ deviceId: String, transport: LocationTransport, sessionGeneration: UInt64?) async throws {}
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool { true }
}

private final class BudgetTestQuitController: TunnelQuitControlling {
    func stopTunnelForQuit() async -> TunnelQuitStopResult { .stopped }
    func retainTunnelForPreservedLocation() {}
    func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>? { nil }
    func resumeLocationCommands(for deviceId: String) {}
}

private struct BudgetWaitTimeout: Error {}

/// Audit 3 AUDIT-11: `TunnelAutoReconnectPolicy` capped the delay at 30 s but never the
/// attempts or the time, so a phone that never came back was retried forever. Like the
/// location recovery budget (PRODUCT_REQUIREMENTS 7.4) it now stops after 30 minutes from
/// the loss or a bounded number of attempts, says so, and only an explicit user action, or
/// a minute of stable operation, starts a new budget.
@MainActor
final class TunnelReconnectBudgetTests: XCTestCase {
    private typealias Policy = TunnelAutoReconnectPolicy
    private let udid = "00008130-0011223344556677"

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !(await condition()) {
            if Date() > deadline {
                XCTFail("Timed out waiting for: \(what)")
                throw BudgetWaitTimeout()
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func inputs(
        stopped: Bool = false, tunnel: TunnelState = .error("Health check failed"),
        since: TimeInterval = 0, failures: Int = 0, sinceLoss: TimeInterval = 0, attempts: Int = 0
    ) -> Policy.Inputs {
        Policy.Inputs(isEnabled: true, mode: .wifi, isStoppedByUser: stopped, tunnel: tunnel, deviceID: udid,
                      phoneBecameVisible: false, secondsSinceLastTry: since, failedAttempts: failures,
                      secondsSinceLoss: sinceLoss, attemptsSinceLoss: attempts)
    }

    private struct Rig {
        let reconnector: TunnelAutoReconnector
        let sleeper: ControlledReconnectSleeper
        let clock: ReconnectTestClock
    }

    private func makeReconnector(_ tunnel: FakeReconnectTunnel) -> Rig {
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let reconnector = TunnelAutoReconnector(environment: TunnelAutoReconnectEnvironment(
            isEnabled: true, tunnel: tunnel, sleeper: sleeper, now: { clock.now }
        ))
        addTeardownBlock { @MainActor in reconnector.cancel() }
        return Rig(reconnector: reconnector, sleeper: sleeper, clock: clock)
    }

    private func loseTunnel(_ tunnel: FakeReconnectTunnel) {
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
    }

    /// Loses the tunnel and lets the 30 minutes pass at the first wait.
    private func exhaustByTime(
        _ tunnel: FakeReconnectTunnel, _ reconnector: TunnelAutoReconnector,
        _ sleeper: ControlledReconnectSleeper, _ clock: ReconnectTestClock
    ) async throws {
        loseTunnel(tunnel)
        try await waitUntil("the first wait") { await sleeper.pendingCount() == 1 }
        clock.now += Policy.maximumDuration
        await sleeper.releaseOldest()
        try await waitUntil("the budget ran out") { reconnector.exhaustedLimit == .duration }
    }

    func testThePolicyStopsAtTheBudgetAndNeverWaitsPastIt() {
        let limit = Policy.maximumDuration
        XCTAssertEqual(limit, AutoReconnectBudget.maxDuration, "the same 30 minutes as the location recovery")
        XCTAssertEqual(Policy.evaluate(inputs(sinceLoss: limit)), .stop(.budgetExhausted(.duration)))
        XCTAssertEqual(Policy.evaluate(inputs(attempts: Policy.maximumAttempts)), .stop(.budgetExhausted(.attempts)))
        XCTAssertEqual(Policy.evaluate(inputs(since: 5, attempts: Policy.maximumAttempts - 1)), .attempt(deviceID: udid))
        XCTAssertEqual(Policy.evaluate(inputs(since: 0, failures: 9, sinceLoss: limit - 3)), .wait(seconds: 3),
                       "the last wait ends with the budget")
        XCTAssertEqual(Policy.evaluate(inputs(since: 30, failures: 9, sinceLoss: limit - 3)), .attempt(deviceID: udid))
        XCTAssertEqual(Policy.evaluate(inputs(tunnel: .running, sinceLoss: limit)), .stop(.connected))
        XCTAssertEqual(Policy.evaluate(inputs(stopped: true, sinceLoss: limit)), .stop(.stoppedByUser))
        // PR 16 review: the budget ends the wait for a Start in flight too (ending it starts nothing).
        XCTAssertEqual(Policy.evaluate(inputs(tunnel: .starting, sinceLoss: limit)), .stop(.budgetExhausted(.duration)))
        XCTAssertEqual(Policy.evaluate(inputs(tunnel: .stopping, attempts: Policy.maximumAttempts)),
                       .stop(.budgetExhausted(.attempts)))
        XCTAssertEqual(Policy.evaluate(inputs(tunnel: .starting, sinceLoss: limit - 60)), .busy(seconds: Policy.busyRecheck),
                       "within the budget a Start in flight is never overlapped")
        // PR 16 review (round 2): the busy recheck never waits past the budget either.
        XCTAssertEqual(Policy.evaluate(inputs(tunnel: .starting, sinceLoss: limit - 1)), .busy(seconds: 1),
                       "the last busy recheck ends with the budget")
    }

    /// PR 16 review: a Start that stays in flight past the budget ends the reconnect, with the notice.
    func testAStartStuckPastTheBudgetEndsTheReconnectWithTheNotice() async throws {
        let tunnel = FakeReconnectTunnel()
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        loseTunnel(tunnel)
        try await waitUntil("the first wait") { await sleeper.pendingCount() == 1 }
        tunnel.state = .starting // a Start the reconnect did not make, still in flight
        try await waitUntil("the busy recheck") {
            let requests = await sleeper.recordedRequests(), pending = await sleeper.pendingCount()
            // The first wait, then the busy recheck (both 5 s, so count them).
            return requests.count == 2 && requests.last == Policy.busyRecheck && pending == 1
        }
        clock.now += Policy.maximumDuration
        await sleeper.releaseOldest()
        try await waitUntil("the budget ran out") { reconnector.exhaustedLimit == .duration }
        XCTAssertFalse(reconnector.isReconnecting)
    }

    /// PR 16 review (round 2): a busy recheck just before the limit waits only what is left.
    func testTheLastBusyRecheckEndsWithTheBudget() async throws {
        let tunnel = FakeReconnectTunnel()
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        let lostAt = clock.now
        loseTunnel(tunnel)
        try await waitUntil("the first wait") { await sleeper.pendingCount() == 1 }
        tunnel.state = .starting // a Start the reconnect did not make, still in flight
        clock.now += Policy.maximumDuration - 2
        await sleeper.releaseOldest()
        try await waitUntil("the busy recheck") {
            let requests = await sleeper.recordedRequests(), pending = await sleeper.pendingCount()
            return requests.count == 2 && pending == 1
        }
        let busyWait = await sleeper.recordedRequests().last
        XCTAssertEqual(busyWait, 2, "the busy recheck is capped to the 2 s left in the budget")
        clock.now += 2
        await sleeper.releaseOldest()
        try await waitUntil("the budget ran out") { reconnector.exhaustedLimit == .duration }
        XCTAssertEqual(clock.now.timeIntervalSince(lostAt), Policy.maximumDuration, "the notice comes at the limit")
        XCTAssertFalse(reconnector.isReconnecting)
    }

    func testAPhoneThatNeverReturnsStopsAfterThirtyMinutes() async throws {
        let tunnel = FakeReconnectTunnel() // every attempt fails
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        let lostAt = clock.now
        loseTunnel(tunnel)
        for _ in 0..<400 {
            try await waitUntil("the next wait or the stop") {
                await sleeper.pendingCount() == 1 || !reconnector.isReconnecting
            }
            guard reconnector.isReconnecting else { break }
            clock.now += await sleeper.recordedRequests().last ?? 0
            await sleeper.releaseOldest()
        }

        XCTAssertFalse(reconnector.isReconnecting)
        XCTAssertEqual(reconnector.exhaustedLimit, .duration)
        XCTAssertEqual(clock.now.timeIntervalSince(lostAt), Policy.maximumDuration, "no wait outlasts the budget")
        XCTAssertEqual(tunnel.automaticStarts.count, 61, "5, 10 and 20 s, then every 30 s until 30 minutes")
        let pending = await sleeper.pendingCount()
        XCTAssertEqual(pending, 0)
        reconnector.noteVisibleDevices([])
        reconnector.noteVisibleDevices([udid])
        reconnector.noteRemotePairingAdvert()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(tunnel.automaticStarts.count, 61, "nothing tries again after the budget ran out")
    }

    func testSignsOfThePhoneCannotPushAttemptsPastTheCap() async throws {
        let tunnel = FakeReconnectTunnel() // every attempt fails
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        loseTunnel(tunnel)
        for _ in 0..<400 {
            try await waitUntil("the next wait or the stop") {
                await sleeper.pendingCount() == 1 || !reconnector.isReconnecting
            }
            guard reconnector.isReconnecting else { break }
            let before = tunnel.automaticStarts.count
            clock.now += Policy.visibilitySpacing
            reconnector.noteVisibleDevices([])
            reconnector.noteVisibleDevices([udid])
            try await waitUntil("the early attempt") {
                tunnel.automaticStarts.count > before || !reconnector.isReconnecting
            }
        }

        XCTAssertEqual(reconnector.exhaustedLimit, .attempts)
        XCTAssertEqual(tunnel.automaticStarts.count, Policy.maximumAttempts)
        XCTAssertFalse(reconnector.isReconnecting)
    }

    func testABriefReturnKeepsTheSpentBudgetAndAStableMinuteStartsANewOne() async throws {
        let tunnel = FakeReconnectTunnel()
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        try await exhaustByTime(tunnel, reconnector, sleeper, clock)

        tunnel.state = .running
        XCTAssertNil(reconnector.exhaustedLimit, "a live tunnel shows no exhausted notice")
        clock.now += Policy.stableResetInterval - 1
        tunnel.state = .error("Health check failed")
        try await waitUntil("stopped again at once") {
            reconnector.exhaustedLimit == .duration && !reconnector.isReconnecting
        }
        XCTAssertTrue(tunnel.automaticStarts.isEmpty, "a flapping tunnel does not earn a new budget")

        tunnel.state = .running
        clock.now += Policy.stableResetInterval
        tunnel.state = .error("Health check failed")
        try await waitUntil("a new reconnect") {
            let waiting = await sleeper.pendingCount() == 1
            return reconnector.isReconnecting && waiting
        }
        XCTAssertNil(reconnector.exhaustedLimit)
    }

    func testAnExplicitUserActionStartsANewBudget() async throws {
        let tunnel = FakeReconnectTunnel()
        let rig = makeReconnector(tunnel)
        let reconnector = rig.reconnector, sleeper = rig.sleeper, clock = rig.clock
        try await exhaustByTime(tunnel, reconnector, sleeper, clock)

        reconnector.resetBudgetForUserAction()
        XCTAssertNil(reconnector.exhaustedLimit)
        loseTunnel(tunnel) // live only briefly, after the user's Reconnect
        try await waitUntil("a new reconnect") {
            let waiting = await sleeper.pendingCount() == 1
            return reconnector.isReconnecting && waiting
        }
    }

    func testTheExhaustedNoticeSaysWhatStoppedAndHowToReconnect() {
        let byTime = Policy.exhaustedText(.duration)
        let byAttempts = Policy.exhaustedText(.attempts)
        XCTAssertTrue(byTime.contains("30 minutes"), byTime)
        XCTAssertTrue(byAttempts.contains("\(Policy.maximumAttempts) attempts"), byAttempts)
        for text in [byTime, byAttempts] {
            XCTAssertTrue(text.contains("stopped"), text)
            XCTAssertTrue(text.contains("tunnel button"), text)
        }
    }

    func testAppStateShowsTheNoticeAndReconnectTunnelEndsIt() async throws {
        let tunnel = FakeReconnectTunnel()
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let deviceManager = BudgetTestDeviceManager(startBackgroundServices: false)
        deviceManager.connectionMode = .wifi
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: FakeLocationInjector(),
            managedLocationSessionSource: BudgetTestManagedSessionSource(),
            deviceManager: deviceManager,
            tunnelQuitController: BudgetTestQuitController(),
            automaticReconnect: AutomaticReconnectEnvironment(
                isEnabled: true, sleeper: ControlledReconnectSleeper(), now: { clock.now }
            ),
            tunnelAutoReconnect: TunnelAutoReconnectEnvironment(
                isEnabled: true, tunnel: tunnel, sleeper: sleeper, now: { clock.now }
            )
        )
        addTeardownBlock { @MainActor in state.tunnelAutoReconnector.cancel() }
        try await exhaustByTime(tunnel, state.tunnelAutoReconnector, sleeper, clock)

        XCTAssertFalse(state.isTunnelAutoReconnecting)
        XCTAssertEqual(state.automaticReconnectNotice, Policy.exhaustedText(.duration))
        await state.reconnectTunnel()
        XCTAssertEqual(tunnel.reconnectCalls.count, 1)
        XCTAssertNil(state.tunnelAutoReconnector.exhaustedLimit)
        XCTAssertNil(state.automaticReconnectNotice)
    }
}

// MARK: - BL-045: same-build live-owner protection on legacy socket & quit

private final class OwnerGuardSessionSource: ManagedLocationSessionSource {
    var adoptedHelperID: UUID? { nil }
    var adoptedHelperSessions: [ManagedLocationHelperSession] { [] }
    var hasRecordedHeldSessions: Bool
    var isHelperRunning: Bool { true }
    var shutdownError: Error?
    private(set) var shutdownCalls = 0

    init(hasRecordedHeldSessions: Bool = false, shutdownError: Error? = nil) {
        self.hasRecordedHeldSessions = hasRecordedHeldSessions
        self.shutdownError = shutdownError
    }

    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        .notConnected("test")
    }
    func start() async throws {}
    func refreshAdoptedHelperSessions() async throws {}
    func shutdownHelper() async throws {
        shutdownCalls += 1
        if let shutdownError { throw shutdownError }
    }
    func clearLocationOverDeviceConnection(_ deviceId: String, transport: LocationTransport, sessionGeneration: UInt64?) async throws {}
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool { true }
}

private final class OwnerGuardQuitController: TunnelQuitControlling {
    private(set) var stopCalls = 0
    private(set) var retainCalls = 0
    func stopTunnelForQuit() async -> TunnelQuitStopResult { stopCalls += 1; return .stopped }
    func retainTunnelForPreservedLocation() { retainCalls += 1 }
    func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>? { nil }
    func resumeLocationCommands(for deviceId: String) {}
}

@MainActor
final class SameBuildHelperOwnershipTests: XCTestCase {
    private var root: URL?
    private var standIns: [Process] = []

    override func tearDownWithError() throws {
        for process in standIns {
            if process.isRunning { process.terminate() }
            TestProcessWatchdog.waitUntilExit(process)
        }
        standIns.removeAll()
        if let root {
            try TestDirectoryCleanup.remove(root, createdAt: root)
            self.root = nil
        }
    }

    private func spawnSleep(_ label: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try TestProcessWatchdog.run(process, seconds: 60, label: label)
        standIns.append(process)
        return process
    }

    /// Finding 1 (BL-045): connectOrLaunch must not terminate a same-build helper with an
    /// unreachable overlong legacy socket when another live PathChanger owns that helper.
    func testConnectOrLaunchLegacySocketFallbackRefusesHelperOwnedByAnotherLivePathChanger() async throws {
        let tempRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pc-bl045-\(UUID().uuidString.prefix(8))", isDirectory: true)
        root = tempRoot
        let longDir = tempRoot
            .appendingPathComponent(String(repeating: "a", count: 60), isDirectory: true)
            .appendingPathComponent(String(repeating: "b", count: 60), isDirectory: true)
        let shortSockDir = tempRoot.appendingPathComponent("s", isDirectory: true)
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shortSockDir, withIntermediateDirectories: true)

        let paths = ManagedLocationHelperPaths(baseDirectory: longDir, socketDirectory: shortSockDir)
        XCTAssertGreaterThan(paths.legacySocketURL.path.utf8.count, 104)
        let token = try paths.prepare()

        let python = tempRoot.appendingPathComponent("python3")
        let bridge = tempRoot.appendingPathComponent("location_bridge.py")
        try Data("python stand-in".utf8).write(to: python)
        try Data("bridge stand-in".utf8).write(to: bridge)

        let helper = try spawnSleep("bl-045 legacy helper")
        let owner = try spawnSleep("bl-045 legacy owner")
        let ownerPID = owner.processIdentifier
        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let record: [String: Any] = [
            "protocol_version": 1,
            "helper_id": UUID().uuidString,
            "pid": Int(helper.processIdentifier),
            "socket_path": paths.legacySocketURL.path,
            "python_path": python.path,
            "python_sha256": hex(try Data(contentsOf: python)),
            "bridge_path": bridge.path,
            "bridge_sha256": hex(try Data(contentsOf: bridge)),
            "token_sha256": hex(Data(token.utf8)),
            "active_sessions": [],
            "recent_results": []
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                              ofItemAtPath: paths.recordURL.path)

        let controller = ManagedLocationHelperController(
            paths: paths,
            pythonPath: python.path,
            bridgePath: bridge.path,
            parentProcessID: { _ in ownerPID }
        )
        do {
            _ = try await controller.connectOrLaunch()
            XCTFail("connectOrLaunch() must refuse terminating a legacy-socket helper owned by another live PathChanger")
        } catch let error as ManagedLocationHelperController.ControllerError {
            guard case .helperInUseByAnotherPathChanger(let reported) = error else {
                return XCTFail("expected helperInUseByAnotherPathChanger, got \(error)")
            }
            XCTAssertEqual(reported, ownerPID)
        }
        XCTAssertTrue(helper.isRunning, "live owner's legacy-socket helper must never be terminated")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.recordURL.path))
    }

    /// Finding 2 (BL-045): a duplicate same-build instance with no held location must still
    /// be able to quit via Cmd+Q when shutdownHelper refuses another live instance's helper,
    /// leaving the other instance's helper and tunnel untouched; Clear and Quit still refuses.
    func testQuitWithoutLocationAllowsExitWhenHelperOwnedByAnotherLivePathChanger() async {
        let errors: [Error] = [
            ManagedLocationHelperController.ControllerError.helperInUseByAnotherPathChanger(4242),
            PersistentLocationBridge.PersistentBridgeError.helperInUseByAnotherPathChanger(4242)
        ]
        for error in errors {
            let source = OwnerGuardSessionSource(shutdownError: error)
            let tunnel = OwnerGuardQuitController()
            let state = AppState(
                startBackgroundServices: false,
                managedLocationSessionSource: source,
                tunnelQuitController: tunnel
            )
            let result = await state.prepareForQuitWithoutLocation()
            XCTAssertEqual(result, .terminate, "duplicate instance must not be trapped on quit for \(error)")
            XCTAssertEqual(source.shutdownCalls, 1)
            XCTAssertEqual(tunnel.retainCalls, 1, "must retain other instance's helper/tunnel at exit")
            XCTAssertEqual(tunnel.stopCalls, 0, "must not disconnect other instance's helper/tunnel")
        }

        // Clear and Quit must still fail honestly instead of claiming another instance's spoof cleared.
        let heldSource = OwnerGuardSessionSource(
            hasRecordedHeldSessions: true,
            shutdownError: ManagedLocationHelperController.ControllerError.helperInUseByAnotherPathChanger(4242)
        )
        let heldTunnel = OwnerGuardQuitController()
        let heldState = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: heldSource,
            tunnelQuitController: heldTunnel
        )
        if case .failed = await heldState.prepareForQuit(.clearAndQuit) {
            XCTAssertEqual(heldTunnel.stopCalls, 0)
        } else {
            XCTFail("Clear and Quit must still report failure when helper is owned by another live PathChanger")
        }

        // Unrelated shutdown errors still block quit as before.
        let timeoutSource = OwnerGuardSessionSource(
            shutdownError: ManagedLocationHelperController.ControllerError.shutdownTimedOut
        )
        let timeoutTunnel = OwnerGuardQuitController()
        let timeoutState = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: timeoutSource,
            tunnelQuitController: timeoutTunnel
        )
        if case .failed = await timeoutState.prepareForQuitWithoutLocation() {
            XCTAssertEqual(timeoutTunnel.retainCalls, 0)
        } else {
            XCTFail("unrelated shutdown errors must still fail quit preparation")
        }
    }

    /// PR #44 review (cubic/sourcery/coderabbit): a real PersistentLocationBridge with
    /// isRunning == false must rethrow helperInUseByAnotherPathChanger from shutdownHelper()
    /// so prepareForQuitWithoutLocation() retains the other instance's tunnel instead of
    /// calling stopTunnelForQuit().
    func testUnstartedRealBridgeRethrowsOwnershipRefusalSoQuitRetainsTunnel() async throws {
        let tempRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pc-bl045-real-\(UUID().uuidString.prefix(8))", isDirectory: true)
        root = tempRoot
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let paths = ManagedLocationHelperPaths(baseDirectory: tempRoot.appendingPathComponent("h", isDirectory: true))
        let token = try paths.prepare()
        let python = tempRoot.appendingPathComponent("python3")
        let bridgeFile = tempRoot.appendingPathComponent("location_bridge.py")
        try Data("python stand-in".utf8).write(to: python)
        try Data("bridge stand-in".utf8).write(to: bridgeFile)
        let helper = try spawnSleep("bl-045 real bridge helper")
        let owner = try spawnSleep("bl-045 real bridge owner")
        let ownerPID = owner.processIdentifier
        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let record: [String: Any] = [
            "protocol_version": 1, "helper_id": UUID().uuidString, "pid": Int(helper.processIdentifier),
            "socket_path": paths.socketURL.path,
            "python_path": python.path, "python_sha256": hex(try Data(contentsOf: python)),
            "bridge_path": bridgeFile.path, "bridge_sha256": hex(try Data(contentsOf: bridgeFile)),
            "token_sha256": hex(Data(token.utf8)), "active_sessions": [], "recent_results": []
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: paths.recordURL.path)

        let controller = ManagedLocationHelperController(
            paths: paths, pythonPath: python.path, bridgePath: bridgeFile.path, parentProcessID: { _ in ownerPID }
        )
        let realBridge = PersistentLocationBridge(helperController: controller)
        XCTAssertFalse(realBridge.isRunning)

        let tunnel = OwnerGuardQuitController()
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: realBridge,
            tunnelQuitController: tunnel
        )
        let quitResult = await state.prepareForQuitWithoutLocation()
        XCTAssertEqual(quitResult, .terminate)
        XCTAssertEqual(tunnel.retainCalls, 1, "unstarted bridge must retain other live instance's tunnel")
        XCTAssertEqual(tunnel.stopCalls, 0, "unstarted bridge must not call stopTunnelForQuit")
        XCTAssertTrue(helper.isRunning)
    }

    /// PR #44 review (sourcery): if a stale activeConnection's helper was replaced on the
    /// same socket path by another helper with a different helper_id, shutdown() must verify
    /// liveness/identity via ping and discard the stale connection without sending quit.
    func testStaleActiveConnectionDoesNotSendQuitToReplacementHelper() async throws {
        let tempRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pc-bl045-stale-\(UUID().uuidString.prefix(8))", isDirectory: true)
        root = tempRoot
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let paths = ManagedLocationHelperPaths(baseDirectory: tempRoot.appendingPathComponent("h", isDirectory: true))
        let token = try paths.prepare()
        let python = tempRoot.appendingPathComponent("python3")
        let bridgeFile = tempRoot.appendingPathComponent("location_bridge.py")
        try Data("python stand-in".utf8).write(to: python)
        try Data("bridge stand-in".utf8).write(to: bridgeFile)

        let firstID = UUID().uuidString
        let replacementID = UUID().uuidString
        let cmdLog = tempRoot.appendingPathComponent("cmds.log")
        let readyFile = tempRoot.appendingPathComponent("ready")
        let script = """
            import json, os, socket, sys
            sp, id1, id2, lp, rf = sys.argv[1:6]
            if os.path.exists(sp): os.unlink(sp)
            os.umask(0o077)
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(sp); s.listen(4)
            with open(rf, 'w'): pass
            count = 0
            while True:
                c, _ = s.accept()
                d = c.recv(4096).decode('utf-8', 'ignore').strip()
                cmd = json.loads(d).get('cmd', '') if d else ''
                with open(lp, 'a') as f: f.write(cmd + '\\n')
                hid = id1 if count == 0 else id2
                count += 1
                c.sendall((json.dumps({'success': True, 'helper_id': hid}) + '\\n').encode()); c.close()
            """
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", script, paths.socketURL.path, firstID, replacementID, cmdLog.path, readyFile.path]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try TestProcessWatchdog.run(server, seconds: 60, label: "bl-045 replacement socket")
        standIns.append(server)
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: readyFile.path) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path))

        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let record: [String: Any] = [
            "protocol_version": 1, "helper_id": firstID, "pid": Int(server.processIdentifier),
            "socket_path": paths.socketURL.path,
            "python_path": python.path, "python_sha256": hex(try Data(contentsOf: python)),
            "bridge_path": bridgeFile.path, "bridge_sha256": hex(try Data(contentsOf: bridgeFile)),
            "token_sha256": hex(Data(token.utf8)), "active_sessions": [], "recent_results": []
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: paths.recordURL.path)

        let controller = ManagedLocationHelperController(
            paths: paths, pythonPath: python.path, bridgePath: bridgeFile.path, parentProcessID: { _ in 1 }
        )
        let adopted = try await controller.refreshConnection()
        XCTAssertEqual(adopted.record.helperID.uuidString, firstID)
        // Simulate the replacement helper publishing its own record on disk and serving replacementID.
        var replacementRecord = record
        replacementRecord["helper_id"] = replacementID
        try JSONSerialization.data(withJSONObject: replacementRecord).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: paths.recordURL.path)

        // shutdown() must detect staleness via ping, never send quit, and report replacement ownership mismatch
        // so prepareForQuitWithoutLocation() retains the tunnel instead of stopping another helper's tunnel.
        do {
            try await controller.shutdown()
            XCTFail("shutdown() must signal helperIdentityMismatch when a replacement helper serves the socket")
        } catch ManagedLocationHelperController.ControllerError.helperIdentityMismatch {
            // Expected.
        }
        let logged = (try? String(contentsOf: cmdLog, encoding: .utf8)) ?? ""
        XCTAssertFalse(logged.contains("quit"), "stale activeConnection must never send quit to replacement helper: \(logged)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.recordURL.path), "replacement helper record must remain intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.socketURL.path), "replacement helper socket must remain intact")
        XCTAssertTrue(server.isRunning)

        // Verify prepareForQuitWithoutLocation() retains the tunnel on helperIdentityMismatch while Clear and Quit fails closed.
        let mismatchSource = OwnerGuardSessionSource(
            hasRecordedHeldSessions: true,
            shutdownError: ManagedLocationHelperController.ControllerError.helperIdentityMismatch
        )
        let mismatchTunnel = OwnerGuardQuitController()
        let mismatchState = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: mismatchSource,
            tunnelQuitController: mismatchTunnel
        )
        let quitResult = await mismatchState.prepareForQuitWithoutLocation()
        XCTAssertEqual(quitResult, .terminate)
        XCTAssertEqual(mismatchTunnel.retainCalls, 1)
        XCTAssertEqual(mismatchTunnel.stopCalls, 0)
        if case .failed = await mismatchState.prepareForQuit(.clearAndQuit) {
            XCTAssertEqual(mismatchTunnel.stopCalls, 0)
        } else {
            XCTFail("Clear and Quit must fail closed on helperIdentityMismatch")
        }
    }

    /// PR #44 independent review: a still-live adopted helper whose ping fails on shutdown()
    /// must rethrow the error and leave helper.json / helper.sock intact so replaceForeignHelper
    /// can fall back to terminate() and Clear and Quit never reports false success.
    func testLiveUnresponsiveAdoptedHelperRethrowsAndPreservesRecordOnShutdown() async throws {
        let tempRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pc-bl045-livefail-\(UUID().uuidString.prefix(8))", isDirectory: true)
        root = tempRoot
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let paths = ManagedLocationHelperPaths(baseDirectory: tempRoot.appendingPathComponent("h", isDirectory: true))
        let token = try paths.prepare()
        let python = tempRoot.appendingPathComponent("python3")
        let bridgeFile = tempRoot.appendingPathComponent("location_bridge.py")
        try Data("python stand-in".utf8).write(to: python)
        try Data("bridge stand-in".utf8).write(to: bridgeFile)

        let helperID = UUID().uuidString
        let readyFile = tempRoot.appendingPathComponent("ready")
        let script = """
            import json, os, socket, sys
            sp, hid, rf = sys.argv[1:4]
            if os.path.exists(sp): os.unlink(sp)
            os.umask(0o077)
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(sp); s.listen(4)
            with open(rf, 'w'): pass
            count = 0
            while True:
                c, _ = s.accept()
                _ = c.recv(4096)
                if count == 0:
                    c.sendall((json.dumps({'success': True, 'helper_id': hid}) + '\\n').encode())
                count += 1
                c.close()
            """
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-c", script, paths.socketURL.path, helperID, readyFile.path]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try TestProcessWatchdog.run(server, seconds: 60, label: "bl-045 unresponsive live helper")
        standIns.append(server)
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: readyFile.path) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path))

        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let record: [String: Any] = [
            "protocol_version": 1, "helper_id": helperID, "pid": Int(server.processIdentifier),
            "socket_path": paths.socketURL.path,
            "python_path": python.path, "python_sha256": hex(try Data(contentsOf: python)),
            "bridge_path": bridgeFile.path, "bridge_sha256": hex(try Data(contentsOf: bridgeFile)),
            "token_sha256": hex(Data(token.utf8)), "active_sessions": [], "recent_results": []
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: paths.recordURL.path)

        let controller = ManagedLocationHelperController(
            paths: paths, pythonPath: python.path, bridgePath: bridgeFile.path, parentProcessID: { _ in 1 }
        )
        _ = try await controller.refreshConnection()

        do {
            try await controller.shutdown()
            XCTFail("shutdown() must rethrow when a still-live adopted helper fails ping")
        } catch is ManagedLocationHelperClient.ClientError {
            // Expected: live helper could not be verified, so shutdown failed honestly.
        }
        XCTAssertTrue(server.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.recordURL.path), "live helper record must not be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.socketURL.path), "live helper socket must not be deleted")
    }
}
