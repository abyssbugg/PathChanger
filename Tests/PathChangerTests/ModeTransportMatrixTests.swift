import XCTest
@testable import PathChanger

@MainActor
final class ModeTransportMatrixTests: XCTestCase {
    private struct MatrixCase {
        let mode: LocationMode
        let transport: LocationTransport
        var name: String { "\(mode.rawValue)-\(transport.rawValue)" }
    }

    private let start = LocationCoordinate(latitude: 37.774900, longitude: -122.419400)
    private let middle = LocationCoordinate(latitude: 37.774905, longitude: -122.419395)
    private let finish = LocationCoordinate(latitude: 37.774910, longitude: -122.419390)

    private var cases: [MatrixCase] {
        LocationMode.allCases.flatMap { mode in
            [LocationTransport.usb, .wifi].map { MatrixCase(mode: mode, transport: $0) }
        }
    }

    private func session(for testCase: MatrixCase, generation: UInt64 = 1) -> LocationSessionIdentity {
        LocationSessionIdentity(
            stableDeviceID: "matrix-device",
            transport: testCase.transport,
            endpointClass: testCase.transport == .usb ? .direct : .remoteServiceDiscovery,
            generation: generation
        )
    }

    private func actionCoordinates(for mode: LocationMode) throws -> [LocationCoordinate] {
        let appMode: AppMode
        let route: [LocationCoordinate]
        let target: LocationCoordinate?
        let current: LocationCoordinate?
        switch mode {
        case .teleport:
            appMode = .teleport; route = []; target = finish; current = nil
        case .jumpTeleport:
            appMode = .jump; route = [middle, finish]; target = finish; current = start
        case .twoSpot:
            appMode = .twospot; route = [start, finish]; target = finish; current = start
        case .multiSpot:
            appMode = .route; route = [start, middle, finish]; target = finish; current = start
        case .joystick:
            appMode = .joystick; route = []; target = start; current = nil
        }
        let plan = SimulationPlanner.plan(
            mode: appMode,
            targetLocation: target,
            currentLocation: current,
            route: route,
            speed: .walking
        )
        switch plan {
        case .teleport(let coordinate):
            return [coordinate]
        case .route(let points):
            return points
        case .joystick(let coordinate):
            return [coordinate, finish]
        case .failed(let reason):
            throw NSError(domain: "MatrixPlan", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }

    private func acknowledge(
        _ coordinate: LocationCoordinate,
        mode: LocationMode,
        session: LocationSessionIdentity,
        coordinator: LocationSessionCoordinator,
        fake: FakeLocationInjector
    ) async throws -> LocationInjectionReceipt {
        coordinator.select(coordinate, mode: mode)
        let request = try coordinator.beginApplication()
        let apply = Task { try await fake.apply(request) }
        await fake.waitUntilApplicationPending()
        XCTAssertFalse(coordinator.state.application.isActive)
        await fake.releaseNextApplication(session: session)
        let receipt = try await apply.value
        XCTAssertNil(coordinator.accept(receipt))
        return receipt
    }

    func testTypedTableContainsEveryModeOverUSBAndWiFi() {
        XCTAssertEqual(cases.count, 10)
        XCTAssertEqual(Set(cases.map(\.mode)), Set(LocationMode.allCases))
        for mode in LocationMode.allCases {
            XCTAssertEqual(cases.filter { $0.mode == mode }.map(\.transport), [.usb, .wifi])
        }
    }

    func testTenCoreCasesAdvanceOnlyByReceiptAndHoldFinalCoordinate() async throws {
        for testCase in cases {
            let fake = FakeLocationInjector()
            let coordinator = LocationSessionCoordinator(injector: fake)
            let identity = session(for: testCase)
            coordinator.connectionReady(identity)
            let coordinates = try actionCoordinates(for: testCase.mode)
            XCTAssertFalse(coordinates.isEmpty, testCase.name)

            if testCase.mode != .teleport { coordinator.beginMovement(testCase.mode) }
            var lastReceipt: LocationInjectionReceipt?
            for coordinate in coordinates {
                lastReceipt = try await acknowledge(
                    coordinate,
                    mode: testCase.mode,
                    session: identity,
                    coordinator: coordinator,
                    fake: fake
                )
            }

            if testCase.mode == .joystick {
                coordinator.stopMovement()
                XCTAssertEqual(coordinator.state.movement, .idle, testCase.name)
            } else if testCase.mode != .teleport {
                coordinator.completeMovement()
                XCTAssertEqual(coordinator.state.movement, .completed(testCase.mode), testCase.name)
            }

            XCTAssertEqual(coordinator.state.desiredLocation, coordinates.last, testCase.name)
            XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, lastReceipt, testCase.name)
            XCTAssertEqual(lastReceipt?.coordinate, coordinates.last, testCase.name)
            XCTAssertTrue(coordinator.state.application.isActive, testCase.name)
            let calls = await fake.calls()
            XCTAssertFalse(calls.contains { if case .clear = $0 { true } else { false } }, testCase.name)
        }
    }

    func testJumpConsumesExactlyOneAcknowledgedHopPerAction() async throws {
        for transport in [LocationTransport.usb, .wifi] {
            let testCase = MatrixCase(mode: .jumpTeleport, transport: transport)
            let fake = FakeLocationInjector()
            let coordinator = LocationSessionCoordinator(injector: fake)
            let identity = session(for: testCase)
            coordinator.connectionReady(identity)
            let hops = try actionCoordinates(for: .jumpTeleport)
            XCTAssertEqual(hops, [middle])
            _ = try await acknowledge(middle, mode: .jumpTeleport, session: identity, coordinator: coordinator, fake: fake)
            XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.coordinate, middle)
            let pendingCount = await fake.pendingApplicationCount()
            XCTAssertEqual(pendingCount, 0)
        }
    }
}

/// AUDIT-04: a Teleport Move and a joystick start wait for a run that ended but whose last
/// apply is still at the bridge, so the two never race on the device.
@MainActor
final class EngineUnwindBeforeMoveTests: XCTestCase {
    private struct InFlightRun {
        let state: AppState
        let fake: FakeLocationInjector
        let run: Task<Void, Never>
    }

    private static let session = LocationSessionIdentity(
        stableDeviceID: "unwind-device", transport: .wifi, endpointClass: .unresolved, generation: 1
    )
    private let stop1 = LocationCoordinate(latitude: 35.68000, longitude: 139.76000)
    private let stop2 = LocationCoordinate(latitude: 35.68090, longitude: 139.76000)
    private let stop3 = LocationCoordinate(latitude: 35.68090, longitude: 139.76110)
    private let target = LocationCoordinate(latitude: 35.69000, longitude: 139.77000)

    /// A Multi-Spot jump run whose second stop is still at the bridge.
    private func makeRunWithAnApplyInFlight() async -> InFlightRun {
        let fake = FakeLocationInjector()
        let state = AppState(startBackgroundServices: false, locationInjector: fake, routeDelay: { _ in })
        state.selectedDevice = Device(id: "unwind-device", displayName: "Unwind Device", connectionType: .wifi)
        state.isTunneldRunning = true
        state.activeMode = .route
        state.autoSpeed = false
        state.customSpeedMps = 20
        state.updateFrequencyHz = 5
        for stop in [stop1, stop2, stop3] { state.stageLocation(stop, for: .route) }
        state.setStopTravelSettings(
            StopTravelSettings(arrival: .jump, jumpTiming: .fixed, holdSeconds: 2, progression: .automatic, repeatMode: .oneWay),
            for: .route
        )
        state.locationSessionCoordinator.connectionReady(Self.session)
        let run = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: Self.session)
        await fake.waitUntilApplicationPending()  // stop 2 is at the bridge
        return InFlightRun(state: state, fake: fake, run: run)
    }

    private func appliedCoordinates(_ fake: FakeLocationInjector) async -> [LocationCoordinate] {
        await fake.calls().compactMap { call -> LocationCoordinate? in
            if case .apply(let request) = call { return request.coordinate }
            return nil
        }
    }

    func testTeleportMoveWaitsForTheEndedRunsApplyBeforeSending() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .teleport  // ends the run; its last apply is still at the bridge
        state.stageLocation(target, for: .teleport)
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        let whileHeld = await appliedCoordinates(fake)
        XCTAssertEqual(whileHeld, [stop1, stop2], "Teleport sends nothing while the ended run's apply is in flight")

        await fake.releaseNextApplication(session: Self.session)
        await inFlight.run.value
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: Self.session)
        await move.value
        let applied = await appliedCoordinates(fake)
        XCTAssertEqual(applied, [stop1, stop2, target])
        XCTAssertEqual(state.currentLocation, target, "the Teleport target is the held location")
    }

    func testJoystickStartWaitsForTheEndedRunsApplyBeforeSending() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .joystick  // ends the run; its last apply is still at the bridge
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        let whileHeld = await appliedCoordinates(fake)
        XCTAssertEqual(whileHeld, [stop1, stop2], "the joystick start point waits for the ended run's apply")

        await fake.releaseNextApplication(session: Self.session)
        await inFlight.run.value
        await fake.waitUntilApplicationPending()
        let applied = await appliedCoordinates(fake)
        XCTAssertEqual(applied.count, 3, "then the joystick start point is sent")
        await fake.releaseNextApplication(session: Self.session)
        await move.value
        await state.stopSimulation()
    }

    /// Lets every pending apply through without waiting when none is pending.
    private func releaseAll(_ fake: FakeLocationInjector, rounds: Int = 4) async {
        for _ in 0..<rounds {
            for _ in 0..<200 { await Task.yield() }
            await fake.releaseNextApplication(session: Self.session)
        }
    }

    /// PR 12 review (BL-004): a Clear that ran while Teleport waited for the ended run
    /// supersedes the Teleport; its target is never sent afterwards.
    func testAClearDuringTheWaitSupersedesTheTeleport() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .teleport
        state.stageLocation(target, for: .teleport)
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        let clear = Task { await state.clearLocation() }
        await releaseAll(fake)
        await inFlight.run.value
        await clear.value
        await releaseAll(fake)
        await move.value
        let applied = await appliedCoordinates(fake)
        XCTAssertFalse(applied.contains(target), "a Clear during the wait wins over the waiting Teleport")
    }

    /// PR 12 review (BL-004): Stop while Teleport waits for the ended run cancels the Teleport.
    func testAStopDuringTheWaitCancelsTheTeleport() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .teleport
        state.stageLocation(target, for: .teleport)
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        await state.stopSimulation()
        await releaseAll(fake)
        await inFlight.run.value
        await move.value
        let applied = await appliedCoordinates(fake)
        XCTAssertEqual(applied, [stop1, stop2], "Stop during the wait sends nothing more")
    }

    /// PR 12 review (BL-006): a second Teleport Move while the first waits is refused;
    /// the target is sent once.
    func testASecondTeleportMoveDuringTheWaitIsRefused() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .teleport
        state.stageLocation(target, for: .teleport)
        let first = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        let second = Task { await state.startSimulation() }
        await releaseAll(fake)
        await inFlight.run.value
        await releaseAll(fake)
        await first.value
        await second.value
        let applied = await appliedCoordinates(fake)
        XCTAssertEqual(applied.filter { $0 == target }.count, 1, "one Teleport target, not two")
        XCTAssertEqual(state.currentLocation, target)
    }

    /// PR 12 review round 2 (CodeRabbit 4977159583): leaving Teleport and coming back while
    /// the Move waits for the ended run is a mode change: the waiting Teleport is not sent.
    func testAModeRoundTripDuringTheWaitSupersedesTheTeleport() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .teleport
        state.stageLocation(target, for: .teleport)
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        state.activeMode = .joystick
        state.activeMode = .teleport
        await releaseAll(fake)
        await inFlight.run.value
        await releaseAll(fake)
        await move.value
        let applied = await appliedCoordinates(fake)
        XCTAssertFalse(applied.contains(target), "a mode change during the wait supersedes the Teleport, even back to Teleport")
    }

    /// PR 12 review (BL-007): the joystick starts from where the ended run left the phone,
    /// not from the point held before the wait.
    func testJoystickStartsFromTheEndedRunsLastAppliedPoint() async {
        let inFlight = await makeRunWithAnApplyInFlight()
        let state = inFlight.state
        let fake = inFlight.fake
        state.activeMode = .joystick
        let move = Task { await state.startSimulation() }
        for _ in 0..<200 { await Task.yield() }
        await fake.releaseNextApplication(session: Self.session)
        await inFlight.run.value
        await fake.waitUntilApplicationPending()
        let applied = await appliedCoordinates(fake)
        XCTAssertEqual(applied.count, 3)
        XCTAssertEqual(applied.last, stop2, "the start point is the ended run's last applied stop")
        await fake.releaseNextApplication(session: Self.session)
        await move.value
        await state.stopSimulation()
    }
}

private final class SuspendedStopQuitController: TunnelQuitControlling {
    var pendingStopTask: Task<Bool, Never>?
    var retryEntered: (() -> Void)?
    var retryContinuation: CheckedContinuation<StopDisconnectStatus?, Never>?
    var stopDisconnectOutcome: StopDisconnectStatus? = .failed([])

    func stopTunnelForQuit() async -> TunnelQuitStopResult { .stopped }
    func retainTunnelForPreservedLocation() {}
    func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>? { pendingStopTask }
    func resumeLocationCommands(for deviceId: String) {}
    func retryStopDisconnectForHeldLocation() async -> StopDisconnectStatus? {
        await withCheckedContinuation { continuation in
            retryContinuation = continuation
            retryEntered?()
        }
    }
}

private final class CancellableProbeSessionSource: ManagedLocationSessionSource {
    let adoptedHelperID: UUID? = UUID()
    let adoptedHelperSessions: [ManagedLocationHelperSession]
    var hasRecordedHeldSessions: Bool { true }
    var isHelperRunning: Bool { true }
    var probeEntered: ((String) -> Void)?
    var probeCallCount: [String: Int] = [:]
    var cancelledDevices: Set<String> = []
    private var continuations: [String: CheckedContinuation<HelperConnectionStatus, Never>] = [:]

    init(deviceID: String) {
        adoptedHelperSessions = [ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(deviceID),
            requestID: UUID().uuidString,
            sessionGeneration: 1,
            physicalTransport: "Network",
            actualChannel: "networkLockdown",
            endpointClass: "direct",
            coordinate: ManagedLocationHelperCoordinate(latitude: 35.6762, longitude: 139.6503),
            acknowledgedAt: 1_789_000_000
        )]
    }

    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probeCallCount[deviceId, default: 0] += 1
                continuations[deviceId] = continuation
                probeEntered?(deviceId)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelledDevices.insert(deviceId)
            }
        }
    }

    func finishProbe(for deviceId: String, status: HelperConnectionStatus = .notConnected("done")) {
        continuations.removeValue(forKey: deviceId)?.resume(returning: status)
    }

    func finishAllPendingProbes() {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending.values {
            continuation.resume(returning: .notConnected("teardown"))
        }
    }

    func start() async throws {}
    func refreshAdoptedHelperSessions() async throws {}
    func shutdownHelper() async throws {}
    func clearLocationOverDeviceConnection(_ deviceId: String, transport: LocationTransport, sessionGeneration: UInt64?) async throws {}
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool { true }
}

private final class RetryAbortConnector: DeviceConnectionOpening {
    var helperPID: Int32? = 42_000
    var disconnectResults: [Bool] = []
    var suspendCalls: [String] = []
    var disconnectCalls: [String] = []
    var suspendNextStatusProbe = false
    var probeEntered: (() -> Void)?
    private var probeContinuation: CheckedContinuation<HelperConnectionStatus, Never>?

    func connectDevice(_ deviceId: String, transport: LocationTransport) async throws -> HelperDeviceConnection {
        HelperDeviceConnection(helperPID: helperPID ?? 42_000, channel: "networkLockdown")
    }

    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        if suspendNextStatusProbe {
            suspendNextStatusProbe = false
            return await withCheckedContinuation { continuation in
                probeContinuation = continuation
                probeEntered?()
            }
        }
        return .connected
    }

    func resumeProbe(_ status: HelperConnectionStatus) {
        probeContinuation?.resume(returning: status)
        probeContinuation = nil
    }

    func helperProcessIdentifierIfRunning() -> Int32? { helperPID }
    @discardableResult
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool {
        disconnectCalls.append(deviceId)
        return disconnectResults.isEmpty ? true : disconnectResults.removeFirst()
    }
    func markDeviceConnectionUnverified(_ deviceId: String) {}
    var activeLocationDeviceId: String? { nil }
    func suspendLocationCommands(for deviceId: String) { suspendCalls.append(deviceId) }
    func resumeLocationCommands(for deviceId: String) {}
    var heldSessionDeviceHashes: [String] { [] }
    var hasRecordedHeldSessions: Bool { false }
    func attachHelperIfNeeded() async -> Bool { true }
}

/// BL-012 / AUDIT-10: stale async completions (tunnel Stop close, Retry Disconnect,
/// rapid device selection) never clobber newer sessions, disengageJoystick never corrupts
/// non-joystick movement, and both disengage and session loss cancel in-flight joystickStartTask.
@MainActor
final class Audit10AsyncGenerationGuardTests: XCTestCase {
    private let deviceID = "00008130-0011223344556677"
    private let otherDeviceID = "00008130-1111111111111111"
    private let pointA = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private let pointB = LocationCoordinate(latitude: 35.6895, longitude: 139.6917)

    private var phoneA: Device {
        Device(id: deviceID, displayName: "iPhone A", connectionType: .wifi,
               productType: "iPhone17,1", productVersion: "18.2", deviceName: "iPhone A")
    }

    private var phoneB: Device {
        Device(id: otherDeviceID, displayName: "iPhone B", connectionType: .wifi,
               productType: "iPhone17,1", productVersion: "18.2", deviceName: "iPhone B")
    }

    private func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !(await condition()) {
            guard Date() < deadline else { XCTFail("timed out"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func makeState(
        injector: FakeLocationInjector,
        quitController: (any TunnelQuitControlling)? = nil,
        managedSource: (any ManagedLocationSessionSource)? = nil
    ) -> AppState {
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: managedSource,
            tunnelQuitController: quitController,
            routeDelay: { _ in }
        )
        state.selectedDevice = phoneA
        state.isTunneldRunning = true
        return state
    }

    private func seedHeldSession(_ state: AppState, generation: UInt64 = 1) throws -> LocationSessionIdentity {
        let session = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: generation
        )
        state.locationSessionCoordinator.select(pointA, mode: .teleport)
        state.locationSessionCoordinator.connectionReady(session)
        let req = try state.locationSessionCoordinator.beginApplication()
        XCTAssertNil(state.locationSessionCoordinator.accept(LocationInjectionReceipt.accepted(
            request: req, endpointClass: .direct,
            session: LocationBridgeSession(sessionID: UUID(), generation: generation),
            outcome: .applied, completedAt: Date(timeIntervalSince1970: 1_789_000_000)
        )))
        state.simulation.currentLocation = pointA
        return session
    }

    func testLateTunnelStopCloseDoesNotClobberNewerSession() async throws {
        let fake = FakeLocationInjector()
        let quitController = SuspendedStopQuitController()
        var resumeStopClose: CheckedContinuation<Bool, Never>?
        quitController.pendingStopTask = Task<Bool, Never> {
            await withCheckedContinuation { resumeStopClose = $0 }
        }
        let state = makeState(injector: fake, quitController: quitController)
        _ = try seedHeldSession(state, generation: 1)

        // User stops tunnel; helper close confirmation is still suspended.
        state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        try await waitFor { resumeStopClose != nil }
        let observation = try XCTUnwrap(state.stopCloseObservationTask)

        // User explicitly reconnects & applies a new location before the old close completes.
        let newerSession = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 2
        )
        state.locationSessionCoordinator.connectionReady(newerSession)
        state.activeMode = .teleport
        state.stageLocation(pointB, for: .teleport)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: newerSession)
        await move.value
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.currentLocation, pointB)

        // Now the old Stop's close confirmation arrives late; await deterministic completion.
        resumeStopClose?.resume(returning: true)
        await observation.value

        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive,
                      "late Stop close confirmation clobbered the newer active session")
        XCTAssertEqual(state.currentLocation, pointB,
                       "late Stop close confirmation cleared the newer location")
    }

    func testPreStopInFlightReceiptDoesNotDiscardConfirmedStopClose() async throws {
        let fake = FakeLocationInjector()
        let quitController = SuspendedStopQuitController()
        var resumeStopClose: CheckedContinuation<Bool, Never>?
        quitController.pendingStopTask = Task<Bool, Never> {
            await withCheckedContinuation { resumeStopClose = $0 }
        }
        let state = makeState(injector: fake, quitController: quitController)
        let session = try seedHeldSession(state, generation: 1)

        // Start a Teleport Move before Stop; leave its receipt in flight.
        state.activeMode = .teleport
        state.stageLocation(pointB, for: .teleport)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()

        // User presses Stop while the pre-Stop Move is still in flight.
        state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        try await waitFor { resumeStopClose != nil }
        let observation = try XCTUnwrap(state.stopCloseObservationTask)

        // Pre-Stop Move's receipt lands before the helper confirms Stop close.
        await fake.releaseNextApplication(session: session)
        await move.value
        XCTAssertEqual(state.currentLocation, pointB)

        // Now the helper confirms Stop closed the connection: location must end cleanly.
        resumeStopClose?.resume(returning: true)
        await observation.value

        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle,
                       "pre-Stop receipt must not cause confirmed Stop close to be discarded")
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNil(state.currentLocation)
    }

    func testPreStopUnresolvedEndpointRefinementDoesNotDiscardConfirmedStopClose() async throws {
        let fake = FakeLocationInjector()
        let quitController = SuspendedStopQuitController()
        var resumeStopClose: CheckedContinuation<Bool, Never>?
        quitController.pendingStopTask = Task<Bool, Never> {
            await withCheckedContinuation { resumeStopClose = $0 }
        }
        let state = makeState(injector: fake, quitController: quitController)
        let provisionalSession = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .unresolved, generation: 1
        )
        state.locationSessionCoordinator.connectionReady(provisionalSession)
        state.activeMode = .teleport
        state.stageLocation(pointB, for: .teleport)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()

        // User stops tunnel while the first Move on an .unresolved session is pending.
        state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        try await waitFor { resumeStopClose != nil }
        let observation = try XCTUnwrap(state.stopCloseObservationTask)

        // Pre-Stop Move's receipt arrives and refines endpointClass from .unresolved -> .direct.
        await fake.releaseNextApplication(session: provisionalSession, endpointClassOverride: .direct)
        await move.value
        XCTAssertEqual(state.currentLocation, pointB)

        // Confirmed Stop close must still end the location despite provisional endpoint refinement.
        resumeStopClose?.resume(returning: true)
        await observation.value

        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle,
                       "provisional .unresolved -> .direct refinement by pre-Stop receipt must not discard confirmed Stop close")
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNil(state.currentLocation)
    }

    func testStopCloseSnapshotRejectsReadyAndNilTransitions() {
        let sessionA = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 1
        )
        let sessionB = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 2
        )
        let withSession = StopCloseSnapshot(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: sessionA
        )
        XCTAssertTrue(withSession.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: sessionA
        ))
        XCTAssertFalse(withSession.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: nil
        ), "ready-to-nil transition must invalidate snapshot")
        XCTAssertFalse(withSession.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: sessionB
        ))

        let withoutSession = StopCloseSnapshot(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: nil
        )
        XCTAssertFalse(withoutSession.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: sessionA
        ), "nil-to-ready transition must invalidate snapshot")

        let unresolvedA = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .unresolved, generation: 1
        )
        let rsdA = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 1
        )
        let provisional = StopCloseSnapshot(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: unresolvedA
        )
        XCTAssertTrue(provisional.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: sessionA
        ), "provisional .unresolved -> .direct refinement on the same session stays current")
        XCTAssertFalse(withSession.isStillCurrent(
            operationGeneration: 1, supersedeGeneration: 1, selectedDeviceID: deviceID, readySession: rsdA
        ), "changing an already-concrete endpoint class must invalidate snapshot")
    }

    func testLateRetryStopDisconnectDoesNotClobberNewerSession() async throws {
        let fake = FakeLocationInjector()
        let quitController = SuspendedStopQuitController()
        var entered = false
        quitController.retryEntered = { entered = true }
        let state = makeState(injector: fake, quitController: quitController)
        _ = try seedHeldSession(state, generation: 1)

        let retry = Task { await state.retryStopDisconnect() }
        try await waitFor { entered }

        // User applies a fresh location while retryStopDisconnect is in flight.
        let newerSession = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 2
        )
        state.locationSessionCoordinator.connectionReady(newerSession)
        state.activeMode = .teleport
        state.stageLocation(pointB, for: .teleport)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: newerSession)
        await move.value
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)

        // Late Retry Disconnect returns confirmed close.
        quitController.retryContinuation?.resume(returning: .confirmed([deviceID]))
        await retry.value

        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive,
                      "late retryStopDisconnect completion clobbered the newer active session")
        XCTAssertEqual(state.currentLocation, pointB,
                       "late retryStopDisconnect completion cleared the newer location")
    }

    func testRetryStopDisconnectAbortsBeforeDisconnectWhenStartInvalidatesLatch() async throws {
        let manager = TunneldManager.shared
        let connector = RetryAbortConnector()
        let previousConnector = manager.deviceConnector
        let previousMode = manager.preferredMode
        let stateMachine = try XCTUnwrap(
            Mirror(reflecting: manager as TunneldManager).children
                .first(where: { $0.label == "stateMachine" })?.value as? TunnelStateMachine
        )
        #if DEBUG
        stateMachine.testModeEnabled = true
        #endif
        manager.stopTunnel()
        manager.deviceConnector = connector
        manager.preferredMode = .wifi
        addTeardownBlock { @MainActor in
            connector.resumeProbe(.notConnected("teardown"))
            manager.stopTunnel()
            manager.resetStopLatchForTesting()
            manager.deviceConnector = previousConnector
            manager.preferredMode = previousMode
            #if DEBUG
            stateMachine.testModeEnabled = false
            #endif
        }

        await manager.startTunnel(deviceId: deviceID)
        try await waitFor { manager.state == .running }

        // Initial Stop fails to confirm disconnect so Retry Disconnect is eligible.
        connector.disconnectResults = [false]
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: deviceID)?.value
        XCTAssertEqual(manager.stopDisconnect, .failed([deviceID]))
        let suspendsBeforeRetry = connector.suspendCalls.count
        let disconnectsBeforeRetry = connector.disconnectCalls.count

        // Start Retry Disconnect and suspend during its connection probe.
        var probeEntered = false
        connector.suspendNextStatusProbe = true
        connector.probeEntered = { probeEntered = true }
        let retry = Task { await manager.retryStopDisconnect() }
        try await waitFor { probeEntered }

        // User explicitly starts tunnel while Retry Disconnect's probe is suspended.
        let restart = Task { await manager.startTunnel(deviceId: deviceID) }
        try await waitFor { !manager.isStoppedByUser }

        // Now release the stale probe with .connected: Retry must abort without suspending/disconnecting.
        connector.resumeProbe(.connected)
        await retry.value
        await restart.value

        XCTAssertEqual(connector.suspendCalls.count, suspendsBeforeRetry,
                       "invalidated Retry Disconnect suspended commands for the restarted session")
        XCTAssertEqual(connector.disconnectCalls.count, disconnectsBeforeRetry,
                       "invalidated Retry Disconnect disconnected the restarted session")
        XCTAssertEqual(manager.state, .running)
        XCTAssertFalse(manager.isStoppedByUser)
    }

    func testDisengageJoystickDoesNotClobberActiveMultiSpotRoute() async throws {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake)
        let session = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state.locationSessionCoordinator.connectionReady(session)
        state.activeMode = .route
        for stop in [pointA, pointB] { state.stageLocation(stop, for: .route) }
        state.setStopTravelSettings(
            StopTravelSettings(arrival: .jump, jumpTiming: .fixed, holdSeconds: 2, progression: .automatic, repeatMode: .oneWay),
            for: .route
        )

        let run = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .moving(.multiSpot))
        XCTAssertTrue(state.isSimulating)

        // Stray disengageJoystick while Multi-Spot owns movement must not stop or cancel the route.
        state.disengageJoystick()
        XCTAssertTrue(state.isSimulating, "disengageJoystick must not clear isSimulating during a Multi-Spot route")
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .moving(.multiSpot),
                       "disengageJoystick must not mark a Multi-Spot route completed")
        if case .applying = state.locationSessionCoordinator.state.application {
            // Expected: route's in-flight step stayed intact.
        } else {
            XCTFail("disengageJoystick cancelled the Multi-Spot route's pending application")
        }

        await state.stopSimulation()
        await fake.releaseNextApplication(session: session)
        await run.value
    }

    func testDisengageAndSessionLossCancelInFlightJoystickStartTask() async throws {
        // Case 1: disengageJoystick cancels an in-flight joystickStartTask.
        let fake1 = FakeLocationInjector()
        let cancelledFlag1 = ReconnectTestFlag()
        await fake1.setApplicationCancellationObserver {
            Task { @MainActor in cancelledFlag1.value = true }
        }
        let state1 = makeState(injector: fake1)
        let session1 = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state1.locationSessionCoordinator.connectionReady(session1)
        state1.activeMode = .joystick
        state1.targetLocation = pointA
        state1.updateJoystickDirection(CGPoint(x: 0, y: 1))
        await fake1.waitUntilApplicationPending()
        state1.disengageJoystick()
        try await waitFor { cancelledFlag1.value }
        await fake1.cancelNextApplication()

        // Case 2: handleLocationSessionLoss cancels an in-flight joystickStartTask.
        let fake2 = FakeLocationInjector()
        let cancelledFlag2 = ReconnectTestFlag()
        await fake2.setApplicationCancellationObserver {
            Task { @MainActor in cancelledFlag2.value = true }
        }
        let state2 = makeState(injector: fake2)
        let session2 = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state2.locationSessionCoordinator.connectionReady(session2)
        state2.activeMode = .joystick
        state2.targetLocation = pointA
        state2.updateJoystickDirection(CGPoint(x: 0, y: 1))
        await fake2.waitUntilApplicationPending()
        state2.device.onLocationSessionLoss?(.tunnelHealthLost)
        try await waitFor { cancelledFlag2.value }
        await fake2.cancelNextApplication()
    }

    func testCancelledJoystickStartDoesNotEraseReplacementStartTask() async throws {
        let fake = FakeLocationInjector()
        var cancelCount = 0
        await fake.setApplicationCancellationObserver {
            Task { @MainActor in cancelCount += 1 }
        }
        let state = makeState(injector: fake)
        let session = LocationSessionIdentity(
            stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state.locationSessionCoordinator.connectionReady(session)
        state.activeMode = .joystick
        state.targetLocation = pointA

        // Enqueue start 1, immediately disengage (cancels start 1 before it runs),
        // then enqueue replacement start 2 before start 1's completion runs.
        state.updateJoystickDirection(CGPoint(x: 0, y: 1))
        state.disengageJoystick()
        state.updateJoystickDirection(CGPoint(x: 1, y: 0))

        // Start 1 exits without applying or erasing start 2; start 2 enters apply.
        await fake.waitUntilApplicationPending()

        // Disengaging now must cancel start 2 (proving start 1 did not erase joystickStartTask).
        state.disengageJoystick()
        try await waitFor { cancelCount == 1 }
        await fake.cancelNextApplication()
    }

    func testRapidDeviceSelectionCancelsPriorSelectionTask() async throws {
        let fake = FakeLocationInjector()
        let source = CancellableProbeSessionSource(deviceID: deviceID)
        addTeardownBlock { @MainActor in source.finishAllPendingProbes() }
        var probedA = false
        source.probeEntered = { id in
            if id == self.deviceID { probedA = true }
        }
        let state = makeState(injector: fake, managedSource: source)
        state.device.availableDevices = [phoneA, phoneB]

        state.device.selectDevice(phoneA)
        try await waitFor { probedA }

        // Rapidly switch to phoneB before phoneA's restore probe finishes.
        state.device.selectDevice(phoneB)
        try await waitFor { source.cancelledDevices.contains(self.deviceID) }
        try await waitFor {
            if case .ready(let identity) = state.locationSessionCoordinator.state.connection {
                return identity.stableDeviceID == self.otherDeviceID
            }
            return false
        }

        // Now deliver a stale .connected response to the cancelled phoneA probe:
        // phoneB must stay ready and phoneA's held location must not be published.
        source.finishProbe(for: deviceID, status: .connected)
        for _ in 0..<20 { await Task.yield() }

        if case .ready(let identity) = state.locationSessionCoordinator.state.connection {
            XCTAssertEqual(identity.stableDeviceID, otherDeviceID,
                           "stale cancelled probe for phoneA overwrote phoneB's ready session")
        } else {
            XCTFail("expected phoneB to remain ready after stale phoneA probe completed")
        }
        XCTAssertNil(state.currentLocation,
                     "stale cancelled phoneA probe must not restore phoneA's location onto phoneB")
    }

    func testSameDeviceRefreshCoalescesInFlightSelectionTask() async throws {
        let fake = FakeLocationInjector()
        let source = CancellableProbeSessionSource(deviceID: deviceID)
        addTeardownBlock { @MainActor in source.finishAllPendingProbes() }
        let state = makeState(injector: fake, managedSource: source)
        state.device.availableDevices = [phoneA]

        state.device.selectDevice(phoneA)
        try await waitFor { source.probeCallCount[self.deviceID] == 1 }

        // Discovery refresh re-emits the same selected device while probe is in flight.
        state.device.selectDevice(phoneA)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(source.cancelledDevices.isEmpty,
                      "same-device refresh must not cancel an in-flight restore probe")
        XCTAssertEqual(source.probeCallCount[deviceID], 1,
                       "same-device refresh must coalesce with the in-flight probe")

        source.finishProbe(for: deviceID, status: .notConnected("done"))
        try await waitFor {
            if case .ready(let identity) = state.locationSessionCoordinator.state.connection {
                return identity.stableDeviceID == self.deviceID
            }
            return false
        }
    }
}
