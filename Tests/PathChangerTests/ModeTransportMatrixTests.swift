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
