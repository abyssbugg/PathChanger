import XCTest
@testable import PathChanger

@MainActor
final class LocationInjectionReceiptTests: XCTestCase {
    private let coordinate = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private let session = LocationSessionIdentity(
        stableDeviceID: "device-internal-001",
        transport: .wifi,
        endpointClass: .remoteServiceDiscovery,
        generation: 7
    )

    func testRequestCarriesStableIdentityCoordinateAndMode() {
        let request = LocationApplicationRequest(
            id: UUID(),
            target: LocationInjectionTarget(stableDeviceID: session.stableDeviceID, transport: session.transport),
            coordinate: coordinate,
            mode: .jumpTeleport
        )
        XCTAssertEqual(request.target.stableDeviceID, session.stableDeviceID)
        XCTAssertEqual(request.coordinate, coordinate)
        XCTAssertEqual(request.mode, .jumpTeleport)
    }

    func testAppliedReceiptEchoesRequestAndSessionMetadata() {
        let requestID = UUID()
        let completedAt = Date(timeIntervalSince1970: 1_789_000_000)
        let receipt = LocationInjectionReceipt(
            requestID: requestID, session: UUID(), coordinate: coordinate,
            transport: session.transport, endpointClass: session.endpointClass,
            sessionGeneration: session.generation, completedAt: completedAt, outcome: .applied
        )
        XCTAssertEqual(receipt.requestID, requestID)
        XCTAssertEqual(receipt.coordinate, coordinate)
        XCTAssertEqual(receipt.transport, .wifi)
        XCTAssertEqual(receipt.endpointClass, .remoteServiceDiscovery)
        XCTAssertEqual(receipt.sessionGeneration, 7)
        XCTAssertEqual(receipt.completedAt, completedAt)
        XCTAssertEqual(receipt.outcome, .applied)
    }

    func testBridgeEventsCarryTypedSessionLifecycle() {
        XCTAssertEqual(LocationBridgeEvent.sessionReady(session), .sessionReady(session))
        XCTAssertEqual(LocationBridgeEvent.sessionLost(session, reason: "link lost"), .sessionLost(session, reason: "link lost"))
        XCTAssertEqual(LocationBridgeEvent.processTerminated(exitCode: 9), .processTerminated(exitCode: 9))
    }

    func testFakeAcknowledgementGatesActiveState() async throws {
        let fake = FakeLocationInjector()
        let coordinator = LocationSessionCoordinator(injector: fake)
        coordinator.connectionReady(session)
        coordinator.select(coordinate, mode: .teleport)
        let request = try coordinator.beginApplication()
        let applyTask = Task { try await fake.apply(request) }

        await fake.waitUntilApplicationPending()
        XCTAssertFalse(coordinator.state.application.isActive)

        await fake.releaseNextApplication(session: session)
        let receipt = try await applyTask.value
        XCTAssertFalse(coordinator.state.application.isActive)
        XCTAssertNil(coordinator.accept(receipt))
        XCTAssertTrue(coordinator.state.application.isActive)
        let calls = await fake.calls()
        XCTAssertEqual(calls, [.apply(request)])
    }

    func testFakeEmitsLifecycleEventsInOrder() async {
        let fake = FakeLocationInjector()
        let stream = await fake.events()
        let collector = Task { () -> [LocationBridgeEvent] in
            var events: [LocationBridgeEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        let lost = LocationBridgeEvent.sessionLost(session, reason: "link lost")

        await fake.emit(.sessionReady(session))
        await fake.emit(lost)
        await fake.emit(.processTerminated(exitCode: 9))
        await fake.finishEvents()

        let expected: [LocationBridgeEvent] = [.sessionReady(session), lost, .processTerminated(exitCode: 9)]
        let emittedEvents = await collector.value
        let calls = await fake.calls()
        XCTAssertEqual(emittedEvents, expected)
        XCTAssertEqual(calls, expected.map(FakeLocationInjector.Call.event))
    }

    func testFakeSupportsQueuedAndFailedApplications() async throws {
        let fake = FakeLocationInjector()
        let request = LocationApplicationRequest(
            id: UUID(),
            target: LocationInjectionTarget(stableDeviceID: session.stableDeviceID, transport: session.transport),
            coordinate: coordinate,
            mode: .twoSpot
        )
        let queuedTask = Task { try await fake.apply(request) }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .queued)
        let queuedReceipt = try await queuedTask.value
        XCTAssertEqual(queuedReceipt.outcome, .queued)

        let failedTask = Task { try await fake.apply(request) }
        await fake.waitUntilApplicationPending()
        await fake.failNextApplication(code: "bridge_failed")
        do {
            _ = try await failedTask.value
            XCTFail("Expected injected application failure")
        } catch {
            XCTAssertEqual(error as? FakeLocationInjector.FakeError, .applicationFailed("bridge_failed"))
        }
    }
}

/// AUD2-2: when the helper cannot persist session ownership after `set_location`, it
/// replies `OWNERSHIP_RECORD_FAILED` with `location_may_be_active: true`
/// (scripts/location_bridge.py `_execute_validated_socket_command`). The phone may hold
/// the point, so the app reads uncertain (as P0-4), never a plain "nothing applied".
@MainActor
final class LocationMayBeActiveTests: XCTestCase {
    private let held = LocationCoordinate(latitude: 36.30, longitude: -86.62)
    private let requested = LocationCoordinate(latitude: 36.40, longitude: -86.70)
    private let picked = LocationCoordinate(latitude: 36.50, longitude: -86.80)
    private let helperError = "Failed to persist helper session ownership: record unavailable"

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// The helper's reply, as `_execute_validated_socket_command` builds it.
    private func helperReply(mayBeActive: Bool?) throws -> PersistentBridgeWireResponse {
        var object: [String: Any] = [
            "success": false,
            "error": helperError,
            "code": "OWNERSHIP_RECORD_FAILED",
            "request_id": UUID().uuidString,
            "session_generation": 1,
            "ownership_record_may_be_stale": true
        ]
        if let mayBeActive { object["location_may_be_active"] = mayBeActive }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(PersistentBridgeWireResponse.self, from: data)
    }

    private func queuedRequest() -> LocationApplicationRequest {
        LocationApplicationRequest(
            id: UUID(), target: .init(stableDeviceID: "device", transport: .usb),
            coordinate: requested, mode: .joystick
        )
    }

    func testTheHelperWarningIsDecoded() throws {
        XCTAssertEqual(try helperReply(mayBeActive: true).locationMayBeActive, true)
        XCTAssertEqual(try helperReply(mayBeActive: false).locationMayBeActive, false)
        XCTAssertNil(try helperReply(mayBeActive: nil).locationMayBeActive)
    }

    func testASetLocationFailureWithTheWarningIsNotAPlainFailure() throws {
        XCTAssertEqual(try helperReply(mayBeActive: true).setLocationFailure as? LocationMayBeActiveError,
                       LocationMayBeActiveError(detail: helperError))
        for flag in [false, nil] as [Bool?] {
            XCTAssertEqual(
                try helperReply(mayBeActive: flag).setLocationFailure as? PersistentLocationBridge.PersistentBridgeError,
                .bridgeError(helperError), "without the warning it stays a plain failure (\(String(describing: flag)))"
            )
        }
        XCTAssertTrue(LocationMayBeActiveError(detail: helperError).localizedDescription.contains("may hold"))
    }

    /// Only `set_location` throws the warning; `clear_location` keeps the plain mapping.
    func testOnlySetLocationThrowsTheWarning() throws {
        let bridge = try source("PathChanger/Device/PersistentLocationBridge.swift")
        let passing = "throw response.setLocationFailure"
        let plain = "throw Self.commandFailure(error: response.error, code: response.code)"
        XCTAssertEqual(bridge.components(separatedBy: passing).count - 1, 1)
        XCTAssertEqual(bridge.components(separatedBy: plain).count - 1, 1, "clear_location keeps the plain mapping")
        let setFailure = try XCTUnwrap(bridge.range(of: "set_location failed (generation"))
        let clearFailure = try XCTUnwrap(bridge.range(of: "clear_location failed (generation"))
        let passingRange = try XCTUnwrap(bridge.range(of: passing))
        let plainRange = try XCTUnwrap(bridge.range(of: plain))
        XCTAssertLessThan(setFailure.lowerBound, passingRange.lowerBound)
        XCTAssertLessThan(bridge.distance(from: setFailure.lowerBound, to: passingRange.lowerBound), 600)
        XCTAssertLessThan(clearFailure.lowerBound, plainRange.lowerBound)
        XCTAssertLessThan(bridge.distance(from: clearFailure.lowerBound, to: plainRange.lowerBound), 600)
    }

    func testTheCoordinatorKeepsTheRequestAsPossiblyHeldAndReadsUncertain() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        let identity = LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
        )
        coordinator.connectionReady(identity)
        coordinator.select(held, mode: .teleport)
        let first = try coordinator.beginApplication()
        XCTAssertNil(coordinator.accept(LocationInjectionReceipt(
            requestID: first.id, session: UUID(), coordinate: held, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )))
        coordinator.select(requested, mode: .teleport)
        let request = try coordinator.beginApplication()
        // A pick made while the reply is out does not replace what the phone may hold.
        coordinator.select(picked, mode: .teleport)

        _ = coordinator.reject(requestID: request.id, error: LocationMayBeActiveError(detail: helperError))

        guard case .uncertain(let lastReceipt, let reason) = coordinator.state.application else {
            return XCTFail("a point the phone may hold must read uncertain, got \(coordinator.state.application)")
        }
        XCTAssertEqual(lastReceipt?.requestID, first.id, "nothing confirmed the new point: the last receipt stays")
        XCTAssertTrue(reason.contains("may hold"), reason)
        XCTAssertEqual(coordinator.state.desiredLocation, requested, "the request's coordinate is kept as possibly held")
        // AUD2-2b (owner 2026-12-07): this test used to end the pick here (the map's target
        // jumped back to the request). The pick now stays staged: visible, movable, never sent.
        XCTAssertEqual(LocationStatusPresentation(state: coordinator.state, deviceVisible: true).desiredCoordinate,
                       picked, "the newer pick stays on the map")
        guard case .failed = coordinator.state.connection else {
            return XCTFail("the connection reconciles (fails, then recovers), got \(coordinator.state.connection)")
        }
        // Reconciliation: once connected again, the possibly held point is applied again.
        coordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 2
        ))
        XCTAssertEqual(try coordinator.beginApplication().coordinate, requested, "recovery reapplies the phone's point, not the pick")
        XCTAssertEqual(LocationStatusPresentation(state: coordinator.state, deviceVisible: true).desiredCoordinate, picked)
    }

    /// AUD2-2b, P0-4 path: an acknowledged receipt whose confirmation failed is the phone's
    /// record; a pick made meanwhile stays staged and only Move sends it.
    func testAPickMadeDuringAnUnconfirmedReplyStaysStagedAndOnlyMoveSendsIt() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        coordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
        ))
        coordinator.select(requested, mode: .teleport)
        let request = try coordinator.beginApplication()
        coordinator.select(picked, mode: .teleport)
        let receipt = LocationInjectionReceipt(
            requestID: request.id, session: UUID(), coordinate: requested, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )
        _ = coordinator.reject(
            requestID: request.id, error: LocationInjectionError.appliedButUnconfirmed(receipt, "record refresh failed")
        )
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.requestID, request.id)
        XCTAssertEqual(coordinator.state.desiredLocation, requested, "the phone's record takes the receipt's point")
        XCTAssertEqual(LocationStatusPresentation(state: coordinator.state, deviceVisible: true).desiredCoordinate, picked)
        coordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 2
        ))
        let reapply = try coordinator.beginApplication()
        XCTAssertEqual(reapply.coordinate, requested, "reconnecting never sends the staged pick")
        _ = coordinator.cancelPendingApplication(requestID: reapply.id)
        coordinator.select(picked, mode: .teleport)
        XCTAssertEqual(try coordinator.beginApplication().coordinate, picked, "Move sends the staged pick")
        coordinator.select(held, mode: .teleport)
        XCTAssertEqual(LocationStatusPresentation(state: coordinator.state, deviceVisible: true).desiredCoordinate,
                       held, "a newer pick replaces the staged one")
    }

    func testWithoutANewerPickNothingIsStaged() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        coordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
        ))
        coordinator.select(requested, mode: .teleport)
        let request = try coordinator.beginApplication()
        _ = coordinator.reject(requestID: request.id, error: LocationMayBeActiveError(detail: helperError))
        XCTAssertEqual(LocationStatusPresentation(state: coordinator.state, deviceVisible: true).desiredCoordinate, requested)
    }

    func testAQueuedPointThePhoneMayHoldIsALossNeverAFailedPoint() {
        var tracker = LocationSessionGenerationTracker()
        let session = tracker.resolve(stableDeviceID: "device", transport: .usb, endpointClass: .direct)
        let request = queuedRequest()
        let event = LocationBridgeEvent.queuedFailure(
            LocationMayBeActiveError(detail: helperError), request: request, session: session, endpointClass: .direct
        )
        XCTAssertEqual(event, .sessionLost(nil, reason: helperError))
        let date = Date(timeIntervalSince1970: 42)
        let plain = LocationBridgeEvent.queuedFailure(
            PersistentLocationBridge.PersistentBridgeError.bridgeError(helperError),
            request: request, session: session, endpointClass: .direct, completedAt: date
        )
        guard case .receipt(let receipt) = plain, case .failed = receipt.outcome else {
            return XCTFail("any other queued failure is a failed receipt, got \(plain)")
        }
        XCTAssertEqual(receipt.requestID, request.id)
    }

    /// The bridge keeps the session record for a point the phone may hold (as for a
    /// cancel), and the queue reports its failures through `queuedFailure`.
    func testTheBridgeKeepsTheSessionRecordAndTheQueueUsesQueuedFailure() throws {
        let bridge = try source("PathChanger/Device/DevLocationBridge.swift")
        let keep = "} catch let mayBeActive as LocationMayBeActiveError {\n"
        let parts = bridge.components(separatedBy: keep)
        XCTAssertEqual(parts.count - 1, 1, "apply catches the warning")
        guard parts.count == 2 else { return }
        let clause = parts[1].components(separatedBy: "} catch").first ?? ""
        XCTAssertTrue(clause.contains("throw mayBeActive"))
        XCTAssertFalse(clause.contains("rollbackApply"), "the session record is kept")
        XCTAssertTrue(parts[1].contains("generationTracker.rollbackApply(applyRollback)"),
                      "the warning is caught before the catch that rolls the record back")
        XCTAssertTrue(bridge.contains("emit(.queuedFailure(error, request: context.request, session: context.session"))
        XCTAssertFalse(bridge.contains("outcome: .failed(code: String(describing: error))"),
                       "the queue builds its failed receipt only through queuedFailure")
    }
}

// MARK: - BL-023 pending-application guard

@MainActor
final class LocationApplicationConcurrencyTests: XCTestCase {
    private let first = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    private let second = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)

    func testBeginApplicationWhenPendingExistsThrowsWithoutOverwritingPending() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        let identity = LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
        )
        coordinator.connectionReady(identity)
        coordinator.select(first, mode: .teleport)
        let pending = try coordinator.beginApplication()

        coordinator.select(second, mode: .teleport)
        XCTAssertThrowsError(try coordinator.beginApplication()) { error in
            XCTAssertEqual(error as? LocationSessionTransitionError, .applicationAlreadyInProgress)
        }

        guard case .applying(let activePendingID, let activeCoord) = coordinator.state.application else {
            return XCTFail("Expected first pending request to remain applying, got \(coordinator.state.application)")
        }
        XCTAssertEqual(activePendingID, pending.id)
        XCTAssertEqual(activeCoord, first)

        let firstReceipt = LocationInjectionReceipt(
            requestID: pending.id, session: UUID(), coordinate: first, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )
        XCTAssertNil(coordinator.accept(firstReceipt), "Original pending request must still accept cleanly")
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, firstReceipt)
    }

    func testBeginApplicationWhenSupersedingPendingReplacesPendingAndKeepsHeldWhileApplying() throws {
        let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
        let held = LocationCoordinate(latitude: 36.30, longitude: -86.62)
        let identity = LocationSessionIdentity(
            stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
        )
        coordinator.connectionReady(identity)
        coordinator.select(held, mode: .teleport)
        let initial = try coordinator.beginApplication()
        let heldReceipt = LocationInjectionReceipt(
            requestID: initial.id, session: UUID(), coordinate: held, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )
        XCTAssertNil(coordinator.accept(heldReceipt))

        coordinator.select(first, mode: .joystick)
        let step1 = try coordinator.beginApplication()
        XCTAssertEqual(coordinator.state.heldWhileApplying, heldReceipt)

        coordinator.select(second, mode: .joystick)
        let replacement = try coordinator.beginApplication(supersedingPending: true)
        XCTAssertNotEqual(replacement.id, step1.id)
        XCTAssertEqual(coordinator.state.heldWhileApplying, heldReceipt)

        let staleReceipt = LocationInjectionReceipt(
            requestID: step1.id, session: UUID(), coordinate: first, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )
        XCTAssertEqual(coordinator.accept(staleReceipt), .requestMismatch)

        let replacementReceipt = LocationInjectionReceipt(
            requestID: replacement.id, session: UUID(), coordinate: second, transport: .wifi,
            endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
        )
        XCTAssertNil(coordinator.accept(replacementReceipt))
        XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.coordinate, second)
    }

    func testAppStateConcurrentMoveWhileApplyingSkipsWithoutClobberingDesiredOrPending() async throws {
        let fake = FakeLocationInjector()
        let (state, session) = makeReadyAppState(fake: fake)

        // Seed an active non-queued application directly on the coordinator so
        // `isOneShotMoveInFlight == false` and `startSimulation()` reaches
        // `applyPlannedLocation()`'s `canEnterPlannedApplication` guard (BL-023).
        state.locationSessionCoordinator.select(first, mode: .teleport)
        let active = try state.locationSessionCoordinator.beginApplication()

        state.stageLocation(second, for: .teleport)
        await state.startSimulation()

        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, first)
        guard case .applying(let pendingID, let coord) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Expected active request to stay applying, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertEqual(pendingID, active.id)
        XCTAssertEqual(coord, first)
        XCTAssertNotNil(state.statusMessage, "refused Move must give user feedback")
        let calls = await fake.calls()
        XCTAssertTrue(calls.isEmpty, "skipped concurrent Move must not call injector.apply")

        let receipt = LocationInjectionReceipt(
            requestID: active.id, session: UUID(), coordinate: first, transport: session.transport,
            endpointClass: session.endpointClass, sessionGeneration: session.generation,
            completedAt: Date(), outcome: .applied
        )
        XCTAssertNil(state.locationSessionCoordinator.accept(receipt))
        XCTAssertFalse(state.isLocationApplicationInFlight)
    }

    func testAppStateFirstMoveInvalidAppliedReceiptBecomesUncertainNeverIdleAndAllowsFollowUpMove() async throws {
        let fake = FakeLocationInjector()
        let (state, session) = makeReadyAppState(fake: fake)

        // First Move returns `.applied` for a mismatched coordinate: the phone may hold an
        // unverified simulated location, so state must be `.uncertain` (never `.idle`),
        // pending work must clear, and a follow-up Move must succeed (BL-023).
        state.stageLocation(first, for: .teleport)
        let badMove = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(
            session: session,
            outcome: .applied,
            coordinateOverride: LocationCoordinate(latitude: 0, longitude: 0)
        )
        await badMove.value
        XCTAssertFalse(state.isLocationApplicationInFlight)
        XCTAssertFalse(state.locationSessionCoordinator.hasActiveNonQueuedApplication)
        guard case .uncertain(let lastReceipt, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Expected .uncertain after invalid .applied receipt on first Move, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertNil(lastReceipt)
        XCTAssertFalse(state.isSimulating)

        state.stageLocation(second, for: .teleport)
        let followUp = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .applied)
        await followUp.value
        XCTAssertEqual(state.currentLocation, second)
        XCTAssertFalse(state.isLocationApplicationInFlight)
    }

    func testAppStateRejectedReceiptClearsPendingAndAllowsFollowUpMove() async throws {
        let fake = FakeLocationInjector()
        let (state, session) = makeReadyAppState(fake: fake)

        // Establish a held location first.
        state.stageLocation(first, for: .teleport)
        let initial = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .applied)
        await initial.value
        XCTAssertEqual(state.currentLocation, first)

        // Next Move receives a mismatched-coordinate `.applied` receipt: coordinator marks
        // application `.uncertain` (retaining the prior acknowledged receipt as context without
        // falsely claiming it is still `.active`), clears pending work, and allows follow-up Move.
        state.stageLocation(second, for: .teleport)
        let badMove = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(
            session: session,
            outcome: .applied,
            coordinateOverride: LocationCoordinate(latitude: 0, longitude: 0)
        )
        await badMove.value
        XCTAssertFalse(state.isLocationApplicationInFlight, "rejected receipt must not leave application in flight")
        XCTAssertFalse(state.locationSessionCoordinator.hasActiveNonQueuedApplication)
        guard case .uncertain(let lastReceipt, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Expected .uncertain after invalid .applied receipt, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertEqual(lastReceipt?.coordinate, first, "last acknowledged receipt stays as uncertain context")

        // Follow-up Move succeeds cleanly.
        let followUp = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .applied)
        await followUp.value
        XCTAssertEqual(state.currentLocation, second)
        XCTAssertFalse(state.isLocationApplicationInFlight)
    }

    func testAppStateFollowUpMoveAfterQueuedReceiptSupersedesCleanlyWithoutLeakingPending() async throws {
        let fake = FakeLocationInjector()
        let (state, session) = makeReadyAppState(fake: fake)
        state.stageLocation(first, for: .teleport)
        let queuedMove = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .queued)
        await queuedMove.value
        XCTAssertNotNil(state.locationSessionCoordinator.queuedPendingRequestID)

        // Follow-up Move supersedes the queued request cleanly and drains pendingApplications.
        state.stageLocation(second, for: .teleport)
        let followUp = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .applied)
        await followUp.value
        XCTAssertEqual(state.currentLocation, second)
        XCTAssertNil(state.locationSessionCoordinator.queuedPendingRequestID)
        XCTAssertFalse(state.isLocationApplicationInFlight, "superseded queued request must not leak pendingApplications")
    }

    private func makeReadyAppState(fake: FakeLocationInjector) -> (AppState, LocationSessionIdentity) {
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: fake
        )
        let device = Device(
            id: "00000000-0000000000000002", displayName: "Test iPhone", connectionType: .wifi,
            productType: "iPhone16,1", productVersion: "17.6", deviceName: "Test iPhone"
        )
        state.availableDevices = [device]
        state.selectedDevice = device
        state.isTunneldRunning = true
        state.activeMode = AppMode.teleport
        let session = LocationSessionIdentity(
            stableDeviceID: device.id, transport: .wifi, endpointClass: .direct, generation: 1
        )
        state.locationSessionCoordinator.connectionReady(session)
        return (state, session)
    }
}
