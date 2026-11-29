import XCTest
@testable import PathChanger

private actor RecordingRecoverySleeper: RecoverySleeping {
    private var delays: [TimeInterval] = []

    func sleep(seconds: TimeInterval) async throws {
        delays.append(seconds)
    }

    func recordedDelays() -> [TimeInterval] { delays }
}

private actor BlockingRecoverySleeper: RecoverySleeping {
    private var continuation: CheckedContinuation<Void, Error>?
    private var entered = false

    func sleep(seconds: TimeInterval) async throws {
        entered = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation = $0 }
        } onCancel: {
            Task { await self.cancelPendingSleep() }
        }
    }

    /// F-18: bounded — a regression that never enters must fail, not hang the suite.
    func waitUntilEntered() async {
        let deadline = Date().addingTimeInterval(5)
        while !entered, Date() < deadline { await Task.yield() }
        if !entered { XCTFail("timed out waiting for the sleeper to be entered") }
    }

    private func cancelPendingSleep() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

@MainActor
final class LocationSessionRecoveryTests: XCTestCase {
    private let coordinate = LocationCoordinate(latitude: 35.681236, longitude: 139.767125)

    private func session(
        transport: LocationTransport,
        endpoint: LocationEndpointClass,
        generation: UInt64
    ) -> LocationSessionIdentity {
        LocationSessionIdentity(
            stableDeviceID: "device-stable",
            transport: transport,
            endpointClass: endpoint,
            generation: generation
        )
    }

    private func seedActive(
        _ coordinator: LocationSessionCoordinator,
        session: LocationSessionIdentity,
        mode: LocationMode = .multiSpot
    ) throws {
        coordinator.select(coordinate, mode: mode)
        coordinator.connectionReady(session)
        let request = try coordinator.beginApplication()
        let receipt = LocationInjectionReceipt.accepted(
            request: request,
            endpointClass: session.endpointClass,
            session: LocationBridgeSession(sessionID: UUID(), generation: session.generation),
            outcome: .applied,
            completedAt: Date(timeIntervalSince1970: 1_789_000_000)
        )
        XCTAssertNil(coordinator.accept(receipt))
    }

    func testUSBReconnectPreservesDesiredAndWaitsForGenerationTwoReceipt() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 1)
        let second = session(transport: .usb, endpoint: .direct, generation: 2)
        try seedActive(coordinator, session: first)
        coordinator.beginMovement(.multiSpot)
        coordinator.connectionLost(reason: "USB disconnected")

        let sleeper = RecordingRecoverySleeper()
        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: ReconnectionStrategy(maxAttempts: 2, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0),
                sleeper: sleeper,
                establishSession: { _, _ in second }
            )
        }

        await injector.waitUntilApplicationPending()
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
        XCTAssertEqual(coordinator.state.movement, .paused(.multiSpot))
        XCTAssertFalse(coordinator.state.application.isActive)

        await injector.releaseNextApplication(session: second)
        let usbResult = await recovery.value
        XCTAssertNil(usbResult)
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.sessionGeneration, 2)
        XCTAssertTrue(coordinator.state.application.isActive)
        // AppState cancels every movement engine on a loss, so nothing is moving after
        // recovery: the location holds and the user starts movement again (§4.4). This
        // asserted `.moving` before, which the GUI showed with no worker running.
        XCTAssertEqual(coordinator.state.movement, .idle)
    }

    func testWiFiRSDReconnectRequiresReapplyNotDeviceRefreshAlone() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .wifi, endpoint: .remoteServiceDiscovery, generation: 1)
        let second = session(transport: .wifi, endpoint: .remoteServiceDiscovery, generation: 2)
        try seedActive(coordinator, session: first, mode: .teleport)
        coordinator.connectionLost(reason: "RSD endpoint lost")

        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: .conservative,
                sleeper: RecordingRecoverySleeper(),
                establishSession: { _, _ in second }
            )
        }

        await injector.waitUntilApplicationPending()
        XCTAssertFalse(coordinator.state.application.isActive, "A refreshed device/session is not recovery success")
        await injector.releaseNextApplication(session: second)
        let wifiResult = await recovery.value
        XCTAssertNil(wifiResult)
        XCTAssertTrue(coordinator.state.application.isActive)
    }

    func testFailoverKeepsStableIdentityAndReappliesBeforeActive() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let usb = session(transport: .usb, endpoint: .direct, generation: 4)
        let wifi = session(transport: .wifi, endpoint: .remoteServiceDiscovery, generation: 5)
        try seedActive(coordinator, session: usb, mode: .joystick)
        coordinator.beginMovement(.joystick)
        coordinator.connectionLost(reason: "USB unavailable; Wi-Fi verified")

        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: .conservative,
                sleeper: RecordingRecoverySleeper(),
                establishSession: { _, previous in
                    XCTAssertEqual(previous?.stableDeviceID, wifi.stableDeviceID)
                    return wifi
                }
            )
        }

        await injector.waitUntilApplicationPending()
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
        XCTAssertEqual(coordinator.state.movement, .paused(.joystick))
        await injector.releaseNextApplication(session: wifi)
        let failoverResult = await recovery.value
        XCTAssertNil(failoverResult)
        XCTAssertEqual(coordinator.state.connection, .ready(identity: wifi))
        XCTAssertTrue(coordinator.state.application.isActive)
    }

    func testRecoveryExhaustionUsesConfiguredBoundAndRetainsDesiredLocation() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 1)
        try seedActive(coordinator, session: first)
        coordinator.connectionLost(reason: "transport lost")
        let sleeper = RecordingRecoverySleeper()
        var attempts = 0
        let strategy = ReconnectionStrategy(
            maxAttempts: 3,
            initialDelaySeconds: 1,
            maxDelaySeconds: 4,
            backoffMultiplier: 2,
            jitterFactor: 0
        )

        let result = await coordinator.recover(
            strategy: strategy,
            sleeper: sleeper,
            establishSession: { _, _ in
                attempts += 1
                throw DeviceError.connectionFailed("still unavailable")
            }
        )

        XCTAssertEqual(result, .recoveryExhausted)
        XCTAssertEqual(attempts, strategy.maxAttempts)
        let delays = await sleeper.recordedDelays()
        XCTAssertEqual(delays, [1, 2])
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
        XCTAssertFalse(coordinator.state.application.isActive)
    }

    /// P0-3: a transport change whose old connection could not be confirmed closed
    /// (P0-2's `transport_switch_close_unconfirmed`) ends the burst at once. No later
    /// attempt, over either transport, may open a replacement next to a connection that
    /// may still hold the location; the last receipt is kept and the location is uncertain.
    func testAnUnconfirmedTransportCloseEndsTheBurstWithNoFurtherAttempt() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 1)
        try seedActive(coordinator, session: first)
        coordinator.connectionLost(reason: "USB disconnected")
        let sleeper = RecordingRecoverySleeper()
        var attempts: [Int] = []
        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: ReconnectionStrategy(maxAttempts: 5, initialDelaySeconds: 1, maxDelaySeconds: 1, backoffMultiplier: 1, jitterFactor: 0),
                sleeper: sleeper,
                establishSession: { attempt, previous in
                    attempts.append(attempt)
                    if attempt > 1 { throw DeviceError.connectionFailed("later attempt") }
                    return self.session(transport: .wifi, endpoint: .unresolved,
                                        generation: (previous?.generation ?? 1) + 1)
                }
            )
        }

        await injector.waitUntilApplicationPending()
        await injector.failNextApplication(
            with: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))
        let result = await recovery.value

        XCTAssertEqual(result, .transportCloseUnconfirmed)
        XCTAssertEqual(attempts, [1], "no attempt after an unconfirmed close")
        XCTAssertTrue(coordinator.previousConnectionMayHoldLocation)
        let delays = await sleeper.recordedDelays()
        XCTAssertEqual(delays, [], "the burst does not wait for another attempt")
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.sessionGeneration, 1)
        XCTAssertFalse(coordinator.state.application.isActive)
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
        let pending = await injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0)
    }

    /// The "old connection may still hold it" flag ends only with device truth: a new
    /// applied receipt (the helper opens a connection only after a confirmed close).
    func testANewAppliedReceiptEndsThePreviousConnectionMayHoldFlag() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        try seedActive(coordinator, session: session(transport: .usb, endpoint: .direct, generation: 1))
        coordinator.connectionLost(reason: "USB disconnected")
        let strategy = ReconnectionStrategy(maxAttempts: 1, initialDelaySeconds: 1, maxDelaySeconds: 1, backoffMultiplier: 1, jitterFactor: 0)
        let first = Task { @MainActor in
            await coordinator.recover(strategy: strategy, sleeper: RecordingRecoverySleeper(),
                                      establishSession: { _, _ in self.session(transport: .wifi, endpoint: .unresolved, generation: 2) })
        }
        await injector.waitUntilApplicationPending()
        await injector.failNextApplication(
            with: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))
        _ = await first.value
        XCTAssertTrue(coordinator.previousConnectionMayHoldLocation)

        let recovered = session(transport: .wifi, endpoint: .unresolved, generation: 3)
        let second = Task { @MainActor in
            await coordinator.recover(strategy: strategy, sleeper: RecordingRecoverySleeper(),
                                      establishSession: { _, _ in recovered })
        }
        await injector.waitUntilApplicationPending()
        await injector.releaseNextApplication(session: recovered)
        _ = await second.value

        XCTAssertTrue(coordinator.state.application.isActive)
        XCTAssertFalse(coordinator.previousConnectionMayHoldLocation)
    }

    /// An explicit apply (Reapply, a Move hop) the helper refuses with an unconfirmed
    /// close sets the flag on its own, without a recovery burst before it.
    func testAnApplyRefusedOnAnUnconfirmedCloseSetsThePreviousConnectionMayHoldFlag() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        try seedActive(coordinator, session: session(transport: .usb, endpoint: .direct, generation: 1))
        XCTAssertFalse(coordinator.previousConnectionMayHoldLocation)

        let request = try coordinator.beginApplication()
        _ = coordinator.reject(
            requestID: request.requestID,
            error: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))

        XCTAssertTrue(coordinator.previousConnectionMayHoldLocation)
        XCTAssertFalse(coordinator.state.application.isActive)
    }

    /// A later failure of another kind (the phone not found, a burst that cannot rebuild
    /// a session) is not device truth: the old connection may still hold the location.
    func testALaterOrdinaryFailureKeepsThePreviousConnectionMayHoldFlag() async throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        try seedActive(coordinator, session: session(transport: .usb, endpoint: .direct, generation: 1))
        let request = try coordinator.beginApplication()
        _ = coordinator.reject(
            requestID: request.requestID,
            error: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))
        XCTAssertTrue(coordinator.previousConnectionMayHoldLocation)

        let result = await coordinator.recover(
            strategy: ReconnectionStrategy(maxAttempts: 1, initialDelaySeconds: 1, maxDelaySeconds: 1, backoffMultiplier: 1, jitterFactor: 0),
            sleeper: RecordingRecoverySleeper(),
            establishSession: { _, _ in throw DeviceError.connectionFailed("No discovery source sees the phone") }
        )

        XCTAssertEqual(result, .recoveryExhausted)
        XCTAssertFalse(coordinator.state.application.isActive)
        XCTAssertTrue(coordinator.previousConnectionMayHoldLocation)
    }

    func testExplicitRetryRequiresANewerGeneration() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 7)
        let stale = session(transport: .usb, endpoint: .direct, generation: 7)
        let fresh = session(transport: .usb, endpoint: .direct, generation: 8)
        try seedActive(coordinator, session: first)
        coordinator.connectionLost(reason: "transport lost")
        var sessions = [stale, fresh]

        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: ReconnectionStrategy(maxAttempts: 2, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0),
                sleeper: RecordingRecoverySleeper(),
                establishSession: { _, _ in sessions.removeFirst() }
            )
        }

        await injector.waitUntilApplicationPending()
        await injector.releaseNextApplication(session: fresh)
        let result = await recovery.value
        XCTAssertNil(result)
        XCTAssertEqual(coordinator.state.connection, .ready(identity: fresh))
    }

    func testRecoveryCancellationIsTerminalButPreservesDesiredLocation() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .wifi, endpoint: .remoteServiceDiscovery, generation: 2)
        try seedActive(coordinator, session: first, mode: .joystick)
        coordinator.beginMovement(.joystick)
        coordinator.connectionLost(reason: "tunnel lost")
        let sleeper = BlockingRecoverySleeper()

        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: .default,
                sleeper: sleeper,
                establishSession: { _, _ in throw DeviceError.connectionFailed("offline") }
            )
        }

        await sleeper.waitUntilEntered()
        recovery.cancel()
        let result = await recovery.value
        XCTAssertEqual(result, .recoveryCancelled)
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
        XCTAssertEqual(coordinator.state.movement, .paused(.joystick))
        XCTAssertFalse(coordinator.state.application.isActive)
    }

    func testTypedLossSourcesPauseMovementAndPreserveDesiredTruth() throws {
        let events: [LocationSessionLossEvent] = [
            .bridgeTerminated(exitCode: 9),
            .heldProcessExited,
            .tunnelHealthLost,
            .selectedDeviceLost(stableDeviceID: "device-stable"),
            .endpointReplaced,
            .appCancelled
        ]

        for event in events {
            let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
            let first = session(transport: .wifi, endpoint: .remoteServiceDiscovery, generation: 1)
            try seedActive(coordinator, session: first, mode: .joystick)
            let receipt = coordinator.state.lastAcknowledgedReceipt
            coordinator.beginMovement(.joystick)

            coordinator.submit(event)

            XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
            XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
            XCTAssertEqual(coordinator.state.movement, .paused(.joystick))
            XCTAssertFalse(coordinator.state.application.isActive)
        }
    }

    func testStaleRecoveryCompletionCannotOverwriteACompletedClear() async throws {
        // F-12a: a recover burst superseded by Clear owns an older location epoch.
        // Its late apply completion must not let finishRecoveryFailure stamp
        // .failed/.uncertain over the Clear's committed .idle.
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 1)
        let second = session(transport: .usb, endpoint: .direct, generation: 2)
        try seedActive(coordinator, session: first)
        coordinator.connectionLost(reason: "transport lost")

        let recovery = Task { @MainActor in
            await coordinator.recover(
                strategy: ReconnectionStrategy(maxAttempts: 1, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0),
                sleeper: RecordingRecoverySleeper(),
                establishSession: { _, _ in second }
            )
        }

        // The burst rebuilt the session and is suspended inside injector.apply.
        await injector.waitUntilApplicationPending()

        // Clear supersedes the burst and commits: location dimension is idle.
        let clearResult = await coordinator.clear()
        XCTAssertNil(clearResult)
        XCTAssertEqual(coordinator.state.application, .idle)

        // The burst's apply now answers — too late, the epoch moved on.
        await injector.releaseNextApplication(session: second)
        let result = await recovery.value
        XCTAssertEqual(result, .recoveryCancelled)

        // The Clear's committed truth stands: no .failed/.uncertain overwrite,
        // and nothing is desired or held anymore.
        XCTAssertEqual(coordinator.state.application, .idle)
        XCTAssertNil(coordinator.state.desiredLocation)
        XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
    }

    func testZeroAttemptRecoveryExhaustsWithoutInvokingSessionFactory() async throws {
        let injector = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: injector)
        let first = session(transport: .usb, endpoint: .direct, generation: 1)
        try seedActive(coordinator, session: first)
        coordinator.connectionLost(reason: "transport lost")
        var attempts = 0

        let result = await coordinator.recover(
            strategy: ReconnectionStrategy(
                maxAttempts: 0,
                initialDelaySeconds: 0,
                maxDelaySeconds: 0,
                backoffMultiplier: 1,
                jitterFactor: 0
            ),
            establishSession: { _, _ in
                attempts += 1
                return first
            }
        )

        XCTAssertEqual(result, .recoveryExhausted)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
    }
}
