//
//  AppStateSimulationTests.swift
//  PathChangerTests
//
//  Multi-Spot waypoint editing and Play dispatch without a live device.
//

import XCTest
@testable import PathChanger

@MainActor
final class AppStateSimulationTests: XCTestCase {

    private final class FakeManagedLocationSessionSource: ManagedLocationSessionSource {
        var adoptedHelperID: UUID?
        var adoptedHelperSessions: [ManagedLocationHelperSession]
        var hasRecordedHeldSessions = false
        var connectionStatus: HelperConnectionStatus = .connected
        private(set) var statusCallCount = 0
        /// Runs inside the liveness probe before it answers (holds it open for a test).
        var statusGate: (@MainActor () async -> Void)?
        /// Recorded sessions survive shutdown (helper could not be stopped).
        var shutdownLeavesRecordedSessions = false
        private(set) var startCallCount = 0
        private(set) var refreshCallCount = 0
        private(set) var shutdownCallCount = 0
        /// Whether this app session started or adopted the helper.
        var isHelperRunning = true
        /// What `start()` throws (it then leaves the helper not running).
        var startError: Error?

        init(helperID: UUID?, sessions: [ManagedLocationHelperSession]) {
            adoptedHelperID = helperID
            adoptedHelperSessions = sessions
        }

        func start() async throws {
            startCallCount += 1
            if let startError { throw startError }
            isHelperRunning = true
        }

        /// Whether each start may replace another build's helper (Refresh may not).
        private(set) var startReplacingFlags: [Bool] = []
        func start(replacingHelperFromAnotherBuild: Bool) async throws {
            startReplacingFlags.append(replacingHelperFromAnotherBuild)
            try await start()
        }

        func refreshAdoptedHelperSessions() async throws {
            refreshCallCount += 1
        }

        func deviceConnectionStatus(
            _ deviceId: String,
            transport: LocationTransport
        ) async -> HelperConnectionStatus {
            statusCallCount += 1
            if let statusGate { await statusGate() }
            return connectionStatus
        }

        func shutdownHelper() async throws {
            shutdownCallCount += 1
            if !shutdownLeavesRecordedSessions {
                hasRecordedHeldSessions = false
            }
        }

        /// What the helper answers to a Clear sent over its own device connection.
        var clearOverConnectionError: Error?
        private(set) var clearOverConnectionCallCount = 0
        private(set) var clearOverConnectionGenerations: [UInt64?] = []
        func clearLocationOverDeviceConnection(
            _ deviceId: String,
            transport: LocationTransport,
            sessionGeneration: UInt64?
        ) async throws {
            clearOverConnectionCallCount += 1
            clearOverConnectionGenerations.append(sessionGeneration)
            if let clearOverConnectionError { throw clearOverConnectionError }
        }

        var disconnectConfirms = true
        private(set) var disconnectCallCount = 0
        func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool {
            disconnectCallCount += 1
            return disconnectConfirms
        }
    }

    /// Clears like `DevLocationBridge`: the real generation tracker validates the session
    /// first and a refusal is `LocationInjectionError.noHeldSession`, thrown before the
    /// helper. Applies are acknowledged on the helper lane (asked .direct, acknowledged RSD).
    private actor TrackerBackedClearInjector: LocationInjecting {
        private var tracker = LocationSessionGenerationTracker()
        private(set) var appliedCoordinates: [LocationCoordinate] = []
        private(set) var helperClearCount = 0
        private(set) var refusedClearCount = 0
        private var holdsNextApply = false
        private var heldApply: CheckedContinuation<Void, Never>?

        /// The next apply waits until `releaseHeldApply`, then fails if it was cancelled
        /// (before the tracker saw it).
        func holdNextApply() { holdsNextApply = true }
        /// The next apply fails as the bridge does when the endpoint is unreachable.
        private var failsNextApply = false
        func failNextApply() { failsNextApply = true }
        /// The next apply is acknowledged by the provider, but its durable confirmation
        /// fails (P0-4 appliedButUnconfirmed), as the bridge reports it.
        private var unconfirmsNextApply = false
        func unconfirmNextApply() { unconfirmsNextApply = true }
        func isHoldingAnApply() -> Bool { heldApply != nil }
        func releaseHeldApply() {
            heldApply?.resume()
            heldApply = nil
        }

        func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt {
            if holdsNextApply {
                holdsNextApply = false
                await withCheckedContinuation { heldApply = $0 }
                try Task.checkCancellation()
            }
            if failsNextApply {
                failsNextApply = false
                throw LocationInjectionError.endpointUnreachable
            }
            let session = tracker.resolve(
                stableDeviceID: request.target.stableDeviceID,
                transport: request.target.transport,
                endpointClass: .direct,
                minimumGeneration: request.sessionGeneration
            )
            guard let acknowledgement = LocationProviderAcknowledgement(
                requestID: request.id, sessionGeneration: session.generation,
                physicalTransport: request.target.transport, channel: .userspaceRSD,
                endpointClass: .remoteServiceDiscovery
            ) else { throw LocationInjectionError.injectionFailed("bad acknowledgement") }
            appliedCoordinates.append(request.coordinate)
            let receipt = try LocationApplicationAcknowledgementRouter.accept(
                request: request, provisionalSession: session,
                acknowledgement: acknowledgement, generationTracker: &tracker
            )
            if unconfirmsNextApply {
                unconfirmsNextApply = false
                throw LocationInjectionError.appliedButUnconfirmed(receipt, "record refresh failed")
            }
            return receipt
        }

        /// A recovery attempt resolves its session in the bridge, then the helper fails
        /// (the phone is gone): the tracker keeps the newer generation, not lost.
        func resolveFailedRecoveryAttempt(_ deviceID: String, transport: LocationTransport, generation: UInt64) {
            _ = tracker.resolve(
                stableDeviceID: deviceID, transport: transport,
                endpointClass: .direct, minimumGeneration: generation
            )
        }

        func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws {
            guard let session else { throw LocationInjectionError.injectionFailed("no session") }
            do {
                try tracker.beginClear(session)
            } catch let refusal as LocationSessionGenerationTracker.AdoptionError {
                refusedClearCount += 1
                throw LocationInjectionError.noHeldSession(String(describing: refusal))
            }
            helperClearCount += 1
            try tracker.completeClear(session)
        }

        func appliedCount() -> Int { appliedCoordinates.count }
    }

    private final class FakeTunnelQuitController: TunnelQuitControlling {
        var stopResult: TunnelQuitStopResult = .stopped
        var onStop: (() -> Void)?
        var helperStop: Task<Bool, Never>?

        func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>? {
            helperStop
        }

        private(set) var resumedDevices: [String] = []
        func resumeLocationCommands(for deviceId: String) {
            resumedDevices.append(deviceId)
        }

        var retryOutcome: StopDisconnectStatus?
        private(set) var retryCalls = 0
        func retryStopDisconnectForHeldLocation() async -> StopDisconnectStatus? {
            retryCalls += 1
            return retryOutcome
        }
        private(set) var stopCallCount = 0
        private(set) var retainCallCount = 0

        func stopTunnelForQuit() async -> TunnelQuitStopResult {
            stopCallCount += 1
            onStop?()
            return stopResult
        }

        func retainTunnelForPreservedLocation() {
            retainCallCount += 1
        }
    }

    private final class AdoptionRecordingLocationInjector: LocationInjecting, @unchecked Sendable {
        private(set) var adoptedReceipts: [(LocationInjectionReceipt, String)] = []
        private(set) var abandonedReceipts: [(LocationInjectionReceipt, String)] = []
        /// Runs inside `adoptManagedSession` after it adopted (holds it open for a test).
        var adoptionGate: (@MainActor () async -> Void)?

        func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt {
            throw LocationInjectionError.injectionFailed("Apply is not used by this restoration test")
        }

        func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws {}

        func adoptManagedSession(
            receipt: LocationInjectionReceipt,
            stableDeviceID: String
        ) async throws {
            adoptedReceipts.append((receipt, stableDeviceID))
            if let adoptionGate { await adoptionGate() }
        }

        func abandonAdoptedSession(_ receipt: LocationInjectionReceipt, stableDeviceID: String) async {
            abandonedReceipts.append((receipt, stableDeviceID))
        }
    }

    /// Stubs the one DeviceManager entry point one-tap reconnect exercises, so
    /// reconnect tests never invoke pymobiledevice3 discovery or clobber the
    /// selected fake device with live host state.
    private final class ReconnectStubDeviceManager: DeviceManager {
        private(set) var refreshCallCount = 0

        override func refreshDevices() async {
            refreshCallCount += 1
        }
    }

    private func makeState(locationInjector: (any LocationInjecting)? = nil) -> AppState {
        AppState(startBackgroundServices: false, locationInjector: locationInjector)
    }

    private let first = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private let second = LocationCoordinate(latitude: 35.6772, longitude: 139.6513)

    private func awaitReadyIdentity(in state: AppState) async throws -> LocationSessionIdentity {
        for _ in 0..<100 {
            if case .ready(let identity) = state.locationSessionCoordinator.state.connection {
                return identity
            }
            await Task.yield()
        }
        throw NSError(
            domain: "AppStateSimulationTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for the device-selection callback"]
        )
    }

    private func drainSelectionCallbacks() async {
        for _ in 0..<100 {
            await Task.yield()
        }
    }

    func testSelectingVerifiedDevicePublishesReadyLocationSession() async throws {
        let state = makeState()
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )

        state.selectDevice(device)
        let identity = try await awaitReadyIdentity(in: state)
        XCTAssertEqual(identity.stableDeviceID, device.id)
        XCTAssertEqual(identity.transport, .usb)
        XCTAssertEqual(identity.endpointClass, .unresolved)
        XCTAssertEqual(identity.generation, 1)
    }

    func testSameDeviceRediscoveryPreservesApplyingIdentityAndRequest() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source
        )
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )

        state.selectDevice(device)
        let original = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.select(first, mode: .teleport)
        let request = try state.locationSessionCoordinator.beginApplication()

        state.selectDevice(device)
        await drainSelectionCallbacks()

        guard case .ready(let rediscovered) = state.locationSessionCoordinator.state.connection else {
            return XCTFail("Expected rediscovery to preserve the ready session")
        }
        XCTAssertEqual(rediscovered, original)
        guard case .applying(let activeRequestID, let coordinate) =
                state.locationSessionCoordinator.state.application else {
            return XCTFail("Expected rediscovery to preserve the in-flight application")
        }
        XCTAssertEqual(activeRequestID, request.id)
        XCTAssertEqual(coordinate, first)
    }

    func testTransportReplacementDuringApplyingBecomesUncertainWithoutNewReadyIdentity() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source
        )
        let usbDevice = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let wifiDevice = Device(
            id: usbDevice.id,
            displayName: usbDevice.displayName,
            connectionType: .wifi,
            productType: usbDevice.productType,
            productVersion: usbDevice.productVersion
        )

        state.selectDevice(usbDevice)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.select(first, mode: .teleport)
        _ = try state.locationSessionCoordinator.beginApplication()

        state.selectDevice(wifiDevice)
        await drainSelectionCallbacks()

        guard case .failed(let reason) = state.locationSessionCoordinator.state.connection else {
            return XCTFail("Expected transport replacement to fail the ready connection")
        }
        XCTAssertTrue(reason.contains("transport changed"))
        guard case .uncertain(let lastReceipt, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Expected in-flight application truth to become uncertain")
        }
        XCTAssertNil(lastReceipt)
    }

    func testDiscoverySyncNeverReplacesThisSessionsOwnLocationWithTheHelperRecord() async throws {
        // Live 2026-11-01: every discovery sync re-adopted the helper's recorded session,
        // which dropped the in-flight hop and set Movement to Idle in every moving mode.
        // Adoption is for a relaunch (no location truth of our own), not mid-session.
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .wifi,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 1,
            physicalTransport: "Network",
            actualChannel: "userspaceRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 36.3, longitude: -86.6),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [session])
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: AdoptionRecordingLocationInjector(),
            managedLocationSessionSource: source
        )
        state.selectDevice(device)
        _ = try await awaitReadyIdentity(in: state)

        // This session is applying a hop of a moving route...
        state.locationSessionCoordinator.select(first, mode: .multiSpot)
        state.locationSessionCoordinator.beginMovement(.multiSpot)
        let request = try state.locationSessionCoordinator.beginApplication()
        // ...when the helper record (now holding the previous hop) is published.
        source.adoptedHelperID = UUID()

        state.selectDevice(device)
        await drainSelectionCallbacks()

        guard case .applying(let requestID, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("the in-flight hop must survive a discovery sync")
        }
        XCTAssertEqual(requestID, request.id)
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .moving(.multiSpot))
    }

    func testRestoreManagedHelperSessionPublishesHeldProviderTruth() async throws {
        let locationInjector = AdoptionRecordingLocationInjector()
        let state = makeState(locationInjector: locationInjector)
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let helperID = UUID()
        let requestID = UUID()
        let coordinate = LocationCoordinate(latitude: 37.33182, longitude: -122.03118)
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: requestID.uuidString,
            sessionGeneration: 9,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            ),
            acknowledgedAt: 1_725_000_000
        )

        state.selectDevice(device)
        let restored = await state.restoreManagedHelperSession(session, helperID: helperID, for: device)
        XCTAssertTrue(restored)

        guard case .ready(let identity) = state.locationSessionCoordinator.state.connection else {
            return XCTFail("Expected adopted helper session to be ready")
        }
        XCTAssertEqual(identity.stableDeviceID, device.id)
        XCTAssertEqual(identity.transport, .usb)
        XCTAssertEqual(identity.endpointClass, .remoteServiceDiscovery)
        XCTAssertEqual(identity.generation, 9)
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .active(
            receipt: try XCTUnwrap(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        ))
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .idle)
        XCTAssertEqual(state.currentLocation, coordinate)
        XCTAssertEqual(state.targetLocation, coordinate)
        XCTAssertTrue(state.isSimulating)
        XCTAssertEqual(locationInjector.adoptedReceipts.count, 1)
        XCTAssertEqual(locationInjector.adoptedReceipts.first?.0.requestID, requestID)
        XCTAssertEqual(locationInjector.adoptedReceipts.first?.1, device.id)
        XCTAssertTrue(locationInjector.abandonedReceipts.isEmpty, "an accepted restore is not abandoned")
    }

    /// Review 2026-11-04 issue 4 (decided): Refresh Devices restores through the helper
    /// but never replaces another build's helper (that would end the location it holds
    /// with no tunnel edge to reapply it). Only Start, Move, Clear and Quit may. Refresh
    /// adopts nothing and says what it found.
    func testTheRefreshRestoreNeverReplacesAHelperFromAnotherBuildAndSaysWhatItFound() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.isHelperRunning = false
        source.startError = PersistentLocationBridge.PersistentBridgeError
            .helperFromAnotherBuildAwaitingStart(holdsLocation: true)
        let state = AppState(startBackgroundServices: false, managedLocationSessionSource: source)
        state.selectDevice(Device(
            id: "00008130-0011223344556677", displayName: "Test Device", connectionType: .wifi,
            productType: "iPhone17,1", productVersion: "27.0"
        ))

        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        XCTAssertEqual(source.startReplacingFlags, [false], "the restore never replaces another build's helper")
        XCTAssertEqual(
            state.statusMessage,
            "A helper from an earlier PathChanger build holds a location; press Start to take over"
        )
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
    }

    func testDeviceFirstStartupRestoresMatchingManagedSession() async throws {
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let helperID = UUID()
        let coordinate = LocationCoordinate(latitude: 37.33182, longitude: -122.03118)
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 11,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            ),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: helperID, sessions: [session])
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source
        )

        state.selectDevice(device)
        let restored = await state.restoreManagedLocationSessionFromSource()
        XCTAssertTrue(restored)

        XCTAssertEqual(source.startCallCount, 1)
        XCTAssertGreaterThanOrEqual(source.statusCallCount, 1, "restore must probe the live connection")
        XCTAssertEqual(state.currentLocation, coordinate)
        XCTAssertTrue(state.isSimulating)
        XCTAssertEqual(
            state.locationSessionCoordinator.state.movement,
            LocationMovementPhase.idle
        )
    }

    func testRestoreRefusesARecordedSessionWhoseConnectionIsGone() async throws {
        // The helper record can outlive a silently dropped link; restoring it without a
        // probe showed a location as held that the device no longer applied.
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .wifi,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 11,
            physicalTransport: "Network",
            actualChannel: "userspaceRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 36.3, longitude: -86.6),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [session])
        source.connectionStatus = .notConnected("probe timed out after 3s")
        let state = AppState(startBackgroundServices: false, managedLocationSessionSource: source)

        state.selectDevice(device)
        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
    }

    /// P0-4: a relaunch after automatic recovery gave up. The helper's record still
    /// lists the held session but its connection is unconfirmed: the relaunch never shows
    /// it Ready or held, starts no automatic wait, and Quit still asks about it.
    func testARelaunchAfterExhaustionNeverShowsTheLocationReady() async throws {
        let device = Device(id: "00008130-0011223344556677", displayName: "Test Device",
                            connectionType: .wifi, productType: "iPhone17,1", productVersion: "27.0")
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString, sessionGeneration: 11, physicalTransport: "Network",
            actualChannel: "userspaceRSD", endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 36.3, longitude: -86.6),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [session])
        source.hasRecordedHeldSessions = true
        source.connectionStatus = .notConnected("no route to host")
        let state = AppState(startBackgroundServices: false, managedLocationSessionSource: source)

        state.selectDevice(device)
        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        let presentation = state.locationPresentation
        XCTAssertFalse(presentation.connectionLabel.hasPrefix("Ready"), presentation.connectionLabel)
        XCTAssertFalse(presentation.isSpoofing)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertNil(state.automaticReconnectExhaustion)
        XCTAssertFalse(state.isAwaitingAutomaticReconnect)
        XCTAssertTrue(state.requiresLocationQuitDecision, "Quit still asks: the helper record lists a held session")
    }

    // MARK: P0-5 relaunch with an unconfirmed helper record (owner, 2026-11-29)

    /// The helper's record from the previous launch: a held location for `wifiPhone`
    /// whose connection the helper cannot confirm.
    private func unconfirmedRecordSource() -> FakeManagedLocationSessionSource {
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(wifiPhone.id),
            requestID: UUID().uuidString, sessionGeneration: 11, physicalTransport: "Network",
            actualChannel: "userspaceRSD", endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 36.3, longitude: -86.6),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [session])
        source.hasRecordedHeldSessions = true
        source.connectionStatus = .notConnected("no route to host")
        return source
    }

    private func referencePresentation(_ state: LocationSessionState) -> LocationStatusPresentation {
        LocationStatusPresentation(
            state: state, deviceVisible: true, hasUnresolvedClear: false,
            isAwaitingAutomaticReconnect: false, isAutomaticReconnectExhausted: false
        )
    }
    private var uncertainLabel: String {
        referencePresentation(LocationSessionState(application: .uncertain(lastReceipt: nil, reason: "reference"))).applicationLabel
    }
    private var idleLabel: String { referencePresentation(LocationSessionState()).applicationLabel }

    /// Relaunched: selecting the phone runs the record restore, which refuses (the
    /// helper cannot confirm its connection); the observer then publishes a provisional
    /// Ready session.
    private func relaunchWithUnconfirmedRecord(
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (AppState, FakeManagedLocationSessionSource, TrackerBackedClearInjector) {
        let injector = TrackerBackedClearInjector()
        let source = unconfirmedRecordSource()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        XCTAssertGreaterThanOrEqual(source.statusCallCount, 1, "the restore asked the helper", file: file, line: line)
        return (state, source, injector)
    }

    /// P0-5: the phone may still hold the recorded location and nothing confirms it, so
    /// the location is Uncertain: never Idle, never held or Ready. Presentation only: the
    /// coordinator is untouched, Apply and Move gate exactly as before, and Clear is
    /// offered (it asks the helper).
    func testARelaunchWithAnUnconfirmedRecordShowsTheLocationUncertain() async throws {
        let (state, _, _) = try await relaunchWithUnconfirmedRecord()
        let presentation = state.locationPresentation
        let coordinatorState = state.locationSessionCoordinator.state

        XCTAssertEqual(presentation.applicationLabel, uncertainLabel)
        XCTAssertNotEqual(presentation.applicationLabel, idleLabel)
        XCTAssertFalse(presentation.isSpoofing, "spoofing still shows off")
        XCTAssertNil(presentation.appliedCoordinate)
        XCTAssertEqual(coordinatorState.application, .idle, "the coordinator is untouched")
        XCTAssertNil(coordinatorState.lastAcknowledgedReceipt)
        let unflagged = referencePresentation(coordinatorState)
        XCTAssertEqual(presentation.canApply, unflagged.canApply, "Apply gates as before")
        XCTAssertEqual(presentation.canMove, unflagged.canMove, "Move gates as before")
        XCTAssertTrue(presentation.canClear, "Clear is offered once the connection is ready")
        XCTAssertFalse(state.locationReapplyAvailability.isAvailable, "nothing held to reapply")
        XCTAssertFalse(state.isAwaitingAutomaticReconnect)
    }

    /// Discovery syncs repeat the restore: each asks the helper again and changes nothing.
    func testRepeatedDiscoverySyncsKeepTheUnconfirmedRecordUncertain() async throws {
        let (state, source, injector) = try await relaunchWithUnconfirmedRecord()
        let presentation = state.locationPresentation
        let coordinatorState = state.locationSessionCoordinator.state
        let message = state.statusMessage
        let probes = source.statusCallCount

        for _ in 0..<3 {
            state.selectDevice(wifiPhone)
            await drainSelectionCallbacks()
            let restored = await state.restoreManagedLocationSessionFromSource()
            XCTAssertFalse(restored)
        }

        XCTAssertGreaterThan(source.statusCallCount, probes, "each sync asks the helper again")
        XCTAssertEqual(state.locationPresentation, presentation)
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        XCTAssertEqual(state.locationSessionCoordinator.state, coordinatorState)
        XCTAssertEqual(state.statusMessage, message)
        XCTAssertEqual(source.clearOverConnectionCallCount, 0)
        XCTAssertEqual(source.shutdownCallCount, 0)
        let applies = await injector.appliedCount()
        XCTAssertEqual(applies, 0)
    }

    /// Wedge regression: Move is never blocked by the unconfirmed record.
    func testMoveAfterARelaunchWithAnUnconfirmedRecordIsNotWedged() async throws {
        let (state, _, injector) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)

        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)

        XCTAssertTrue(state.locationPresentation.isSpoofing, "the acknowledged Move is held")
        XCTAssertNotEqual(state.locationPresentation.applicationLabel, uncertainLabel)
    }

    /// Wedge regression: Clear asks the helper once the connection is ready, and a
    /// confirmed Clear ends Uncertain.
    func testClearAfterARelaunchWithAnUnconfirmedRecordAsksTheHelperAndEndsUncertain() async throws {
        let (state, source, injector) = try await relaunchWithUnconfirmedRecord()
        source.connectionStatus = .connected
        XCTAssertTrue(state.locationPresentation.canClear)

        await state.clearLocation()

        XCTAssertEqual(source.clearOverConnectionCallCount, 1, "the helper is asked")
        XCTAssertEqual(state.statusMessage, "Location cleared")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel, "a confirmed Clear ends Uncertain")
        XCTAssertFalse(state.locationPresentation.isSpoofing)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    /// A restore the helper later confirms shows the location held, and a confirmed
    /// Clear after it ends at Idle, not Uncertain.
    func testAConfirmedRestoreAfterAnUnconfirmedRelaunchEndsUncertain() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        source.connectionStatus = .connected

        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertTrue(restored)
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertTrue(state.locationPresentation.isSpoofing)
        XCTAssertNotEqual(state.locationPresentation.applicationLabel, uncertainLabel)

        source.adoptedHelperSessions = []
        await state.clearLocation()

        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel)
    }

    /// A record that no longer lists the phone (the helper ended it) ends Uncertain.
    func testARecordThatNoLongerListsThePhoneEndsUncertain() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        source.adoptedHelperSessions = []

        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel)
    }

    /// A helper that is gone holds no session: the location ends Uncertain.
    func testAHelperThatIsGoneEndsUncertain() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        source.adoptedHelperID = nil

        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel)
    }

    /// A Clear while a restore probe is out decides about the record: the probe that
    /// answers afterwards (unconfirmed) must not bring Uncertain back.
    func testAClearDuringAnUnconfirmedRestoreProbeIsNotUndoneAsUncertain() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()
        let gate = ProbeGate()
        source.statusGate = { await gate.hold() }
        let restore = Task { await state.restoreManagedLocationSessionFromSource() }
        await waitFor({ gate.entered }, "probe gate entered")
        source.statusGate = nil

        // The Clear is confirmed over the helper's connection and the helper's record
        // then drops the session; only the held probe still answers "not connected".
        source.connectionStatus = .connected
        await state.clearLocation()
        XCTAssertEqual(source.clearOverConnectionCallCount, 1)
        source.adoptedHelperSessions = []
        source.connectionStatus = .notConnected("no route to host")
        gate.release()
        let restored = await restore.value
        await drainSelectionCallbacks()

        XCTAssertFalse(restored)
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel,
                       "the Clear decided; the stale probe must not bring Uncertain back")
    }

    // MARK: P0-5b connection truth and ambiguous records (owner, 2026-11-30)

    private let notConfirmedLabel = PathChangerTestEnvironment.isAppHosted() ? "Not confirmed" : NSLocalizedString("location.status.connection.unconfirmed", comment: "") // AUD2-5: SwiftPM has no app strings; the state is still checked

    /// (a) The provisional session is not a probe: while the helper cannot confirm the
    /// connection, neither the Connection label nor the chip reads Ready. Gating is
    /// unchanged (Clear still offered, Apply and Move as without the record).
    func testARelaunchWithAnUnconfirmedRecordDoesNotShowTheConnectionReady() async throws {
        let (state, _, _) = try await relaunchWithUnconfirmedRecord()
        let presentation = state.locationPresentation
        let unflagged = referencePresentation(state.locationSessionCoordinator.state)

        XCTAssertNotEqual(presentation.connectionLabel, unflagged.connectionLabel, "never Ready")
        XCTAssertEqual(presentation.connectionLabel, notConfirmedLabel)
        XCTAssertEqual(state.connectionChipLabel, notConfirmedLabel)
        XCTAssertEqual(presentation.canApply, unflagged.canApply)
        XCTAssertEqual(presentation.canMove, unflagged.canMove)
        XCTAssertTrue(presentation.canClear)
    }

    /// (a) A probe that proves the connection shows it Ready again.
    func testAProbeThatConfirmsTheConnectionShowsItReady() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()
        source.connectionStatus = .connected

        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertTrue(restored)
        XCTAssertEqual(state.locationPresentation.connectionLabel,
                       referencePresentation(state.locationSessionCoordinator.state).connectionLabel)
        XCTAssertNotEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)
    }

    private func ambiguousRecordSource() -> FakeManagedLocationSessionSource {
        let sessions = [11, 12].map { generation in
            ManagedLocationHelperSession(
                deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(wifiPhone.id),
                requestID: UUID().uuidString, sessionGeneration: UInt64(generation), physicalTransport: "Network",
                actualChannel: "userspaceRSD", endpointClass: "remoteServiceDiscovery",
                coordinate: ManagedLocationHelperCoordinate(latitude: 36.0 + Double(generation) / 100, longitude: -86.6),
                acknowledgedAt: 1_725_000_000
            )
        }
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: sessions)
        source.hasRecordedHeldSessions = true
        source.connectionStatus = .connected
        return source
    }

    /// (b) Two recorded sessions for one phone: which one it holds is unknown, so the
    /// location is Uncertain on every sync (never Idle, never adopted); the connection is
    /// not what is ambiguous. Clear asks the helper and ends it; Move is not wedged.
    func testAnAmbiguousRecordShowsTheLocationUncertainAndClearEndsIt() async throws {
        let injector = TrackerBackedClearInjector()
        let source = ambiguousRecordSource()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)

        for _ in 0..<3 {
            let restored = await state.restoreManagedLocationSessionFromSource()
            XCTAssertFalse(restored, "an ambiguous record is never adopted")
            XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        }
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertFalse(state.locationPresentation.isSpoofing)
        XCTAssertEqual(state.locationPresentation.connectionLabel,
                       referencePresentation(state.locationSessionCoordinator.state).connectionLabel)
        XCTAssertTrue(state.locationPresentation.canClear)

        await state.clearLocation()

        XCTAssertEqual(source.clearOverConnectionCallCount, 1, "the helper is asked")
        XCTAssertEqual(state.locationPresentation.applicationLabel, idleLabel)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    /// Owner-approved (2026-11-30): a Clear that never reached the phone leaves the
    /// helper's record, and a later discovery sync shows the location Uncertain again:
    /// the phone may still hold it.
    func testAClearThatNeverReachedThePhoneLeavesTheRecordedLocationUncertain() async throws {
        let (state, source, _) = try await relaunchWithUnconfirmedRecord()

        await state.clearLocation()
        XCTAssertEqual(source.clearOverConnectionCallCount, 0, "the Clear never reached the phone")
        let restored = await state.restoreManagedLocationSessionFromSource()

        XCTAssertFalse(restored)
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        XCTAssertFalse(state.locationPresentation.isSpoofing)
    }

    // MARK: P0-5c: only this session's acknowledged receipt for the same phone ends the record

    /// An acknowledged Move proves the connection and replaces the recorded location:
    /// the connection reads as without the record and the location is the new point.
    func testAnAcknowledgedMoveForTheSamePhoneEndsNotConfirmed() async throws {
        let (state, _, injector) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)

        state.stageLocation(second, for: .teleport)
        await state.startSimulation()

        let appliedCount = await injector.appliedCount()
        XCTAssertEqual(appliedCount, 1, "the Move reached the injector")
        XCTAssertNotNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNil(state.unadoptedRecordedLocation)
        let presentation = state.locationPresentation
        XCTAssertEqual(presentation.connectionLabel,
                       referencePresentation(state.locationSessionCoordinator.state).connectionLabel)
        XCTAssertNotEqual(presentation.connectionLabel, notConfirmedLabel)
        XCTAssertNotEqual(state.connectionChipLabel, notConfirmedLabel)
        XCTAssertNotEqual(presentation.applicationLabel, uncertainLabel)
        XCTAssertEqual(presentation.appliedCoordinate, second)
    }

    /// A receipt acknowledged for another phone says nothing about this phone's record.
    func testAnAcknowledgedReceiptForAnotherPhoneKeepsTheRecordUnconfirmed() async throws {
        let (state, _, _) = try await relaunchWithUnconfirmedRecord()
        let coordinator = state.locationSessionCoordinator
        let otherPhone = LocationSessionIdentity(
            stableDeviceID: "other-phone-\(UUID().uuidString)", transport: .wifi,
            endpointClass: .unresolved, generation: 900
        )
        coordinator.connectionReady(otherPhone)
        coordinator.select(second, mode: .teleport)
        let request = try coordinator.beginApplication()
        let error = coordinator.accept(LocationInjectionReceipt(
            requestID: request.id, session: UUID(), coordinate: request.coordinate,
            transport: .wifi, endpointClass: .remoteServiceDiscovery,
            sessionGeneration: request.sessionGeneration ?? otherPhone.generation,
            completedAt: Date(), outcome: .applied
        ))
        XCTAssertNil(error, "the other phone's receipt is acknowledged")
        XCTAssertNotNil(coordinator.state.lastAcknowledgedReceipt)

        XCTAssertEqual(state.unadoptedRecordedLocation?.deviceID, wifiPhone.id)
        XCTAssertEqual(state.unadoptedRecordedLocation?.reason, .connectionUnconfirmed)
        XCTAssertEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)
    }

    /// Another phone's receipt still held when this phone's session becomes ready again
    /// was never acknowledged for this phone: a receipt is judged when it is committed.
    func testAnotherPhonesReceiptDoesNotEndTheRecordWhenThisPhoneIsReadyAgain() async throws {
        let (state, _, _) = try await relaunchWithUnconfirmedRecord()
        let coordinator = state.locationSessionCoordinator
        guard case .ready(let recordedPhone) = coordinator.state.connection else {
            return XCTFail("the recorded phone's session is ready")
        }
        let otherPhone = LocationSessionIdentity(
            stableDeviceID: "other-phone-\(UUID().uuidString)", transport: .wifi,
            endpointClass: .unresolved, generation: 900
        )
        coordinator.connectionReady(otherPhone)
        coordinator.select(second, mode: .teleport)
        let request = try coordinator.beginApplication()
        XCTAssertNil(coordinator.accept(LocationInjectionReceipt(
            requestID: request.id, session: UUID(), coordinate: request.coordinate,
            transport: .wifi, endpointClass: .remoteServiceDiscovery,
            sessionGeneration: request.sessionGeneration ?? otherPhone.generation,
            completedAt: Date(), outcome: .applied
        )))

        coordinator.connectionReady(recordedPhone)

        XCTAssertNotNil(coordinator.state.lastAcknowledgedReceipt, "the other phone's receipt is still held")
        XCTAssertEqual(state.unadoptedRecordedLocation?.deviceID, wifiPhone.id)
        XCTAssertEqual(state.unadoptedRecordedLocation?.reason, .connectionUnconfirmed)
        XCTAssertEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)
    }

    /// The acknowledged Move replaces an ambiguous record too: the location is the new
    /// point, no longer Uncertain.
    func testAnAcknowledgedMoveForTheSamePhoneEndsAnAmbiguousRecord() async throws {
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: ambiguousRecordSource())
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        _ = await state.restoreManagedLocationSessionFromSource()
        XCTAssertEqual(state.unadoptedRecordedLocation?.reason, .ambiguous)
        XCTAssertEqual(state.locationPresentation.applicationLabel, uncertainLabel)

        state.stageLocation(second, for: .teleport)
        await state.startSimulation()

        let appliedCount = await injector.appliedCount()
        XCTAssertEqual(appliedCount, 1)
        XCTAssertNil(state.unadoptedRecordedLocation)
        XCTAssertNotEqual(state.locationPresentation.applicationLabel, uncertainLabel)
        XCTAssertEqual(state.locationPresentation.appliedCoordinate, second)
    }

    /// Owner-approved (2026-11-30): a Move the provider acknowledged whose durable
    /// confirmation failed ends the relaunch record (the phone was given the new point),
    /// and is safe because nothing claims more than that: the connection is lost, never
    /// Ready and never "Not confirmed", and the location is Uncertain at the new point.
    func testAnAcknowledgedButUnconfirmedMoveEndsTheRecordWithoutClaimingReady() async throws {
        let (state, _, injector) = try await relaunchWithUnconfirmedRecord()
        XCTAssertEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)

        await injector.unconfirmNextApply()
        state.stageLocation(second, for: .teleport)
        await state.startSimulation()

        let appliedCount = await injector.appliedCount()
        XCTAssertEqual(appliedCount, 1, "the provider was given the new point")
        XCTAssertNil(state.unadoptedRecordedLocation, "the relaunch record no longer applies")
        if case .ready = state.locationSessionCoordinator.state.connection {
            XCTFail("an unconfirmed Move does not leave the connection ready")
        }
        let presentation = state.locationPresentation
        let readyLabel = "Ready" // every connection.ready.* label in en.lproj starts with it
        for label in [presentation.connectionLabel, state.connectionChipLabel] {
            XCTAssertFalse(label.hasPrefix(readyLabel), "never Ready: \(label)")
            XCTAssertNotEqual(label, notConfirmedLabel)
        }
        XCTAssertEqual(presentation.applicationLabel, uncertainLabel)
        // The new point is the one the location is uncertain about: the acknowledged
        // receipt and the desired coordinate. It is never shown as applied (no ready session).
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate, second)
        XCTAssertEqual(presentation.desiredCoordinate, second)
        XCTAssertNil(presentation.appliedCoordinate)
    }

    /// A Move that fails, or has not been acknowledged yet, proves nothing.
    func testAFailedOrUnacknowledgedMoveKeepsTheRecordUnconfirmed() async throws {
        let (state, _, injector) = try await relaunchWithUnconfirmedRecord()

        await injector.holdNextApply()
        state.stageLocation(second, for: .teleport)
        let move = Task { await state.startSimulation() }
        await waitFor({ await injector.isHoldingAnApply() }, "the apply is held")
        XCTAssertNotEqual(state.locationSessionCoordinator.state.application, .idle, "applying")
        XCTAssertEqual(state.unadoptedRecordedLocation?.reason, .connectionUnconfirmed, "while unacknowledged")
        XCTAssertEqual(state.locationPresentation.connectionLabel, notConfirmedLabel)
        move.cancel()
        await injector.releaseHeldApply()
        await move.value

        await injector.failNextApply()
        state.stageLocation(first, for: .teleport)
        await state.startSimulation()
        let appliedCount = await injector.appliedCount()
        XCTAssertEqual(appliedCount, 0, "nothing was acknowledged")
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertEqual(state.unadoptedRecordedLocation?.deviceID, wifiPhone.id, "after a failure")
        XCTAssertEqual(state.unadoptedRecordedLocation?.reason, .connectionUnconfirmed)
    }

    /// Holds the helper liveness probe open until the test releases it.
    @MainActor
    private final class ProbeGate {
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        func hold() async {
            entered = true
            await withCheckedContinuation { waiter = $0 }
        }
        func release() {
            waiter?.resume()
            waiter = nil
        }
    }

    func testAClearDuringTheRestoreProbeIsNotUndoneByTheHelperRecord() async throws {
        // The restore reads the helper record, then probes the connection (up to 8 s).
        // A Clear that started and finished during the probe left the app owning no
        // operation, so the restore adopted the pre-Clear record: the GUI showed a held
        // location the phone no longer had (false active, PRODUCT_REQUIREMENTS 4).
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 11,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 37.33182, longitude: -122.03118),
            acknowledgedAt: 1_725_000_000
        )
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [session])
        let gate = ProbeGate()
        source.statusGate = { await gate.hold() }
        let injector = FakeLocationInjector()
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: source
        )
        state.selectedDevice = device
        state.locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: device.id, transport: .usb, endpointClass: .unresolved, generation: 1
        ))

        let restore = Task { await state.restoreManagedLocationSessionFromSource() }
        await waitFor({ gate.entered }, "probe gate entered")
        await state.clearLocation()
        XCTAssertEqual(state.statusMessage, "Location cleared")
        source.statusGate = nil
        gate.release()
        let restored = await restore.value

        XCTAssertFalse(restored, "a record read before the Clear is stale after it")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNil(state.currentLocation)
    }

    func testAConfirmedClearThatSawAConnectionLossReportsTheHelperConnectionTruthfully() async throws {
        // A loss reported while the Clear was out (a replaced helper connection, a
        // transport change) left the Connection chip on Lost after the helper confirmed
        // the Clear over that very connection. After the Clear, the helper's own probe
        // decides: a live (replaced or reopened) connection is Ready again, a dead one
        // stays Lost.
        for status in [HelperConnectionStatus.connected, .notConnected("no route to host")] {
            let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
            source.connectionStatus = status
            let injector = FakeLocationInjector()
            let state = AppState(
                startBackgroundServices: false,
                locationInjector: injector,
                managedLocationSessionSource: source
            )
            let device = Device(id: "00008130-0011223344556677", displayName: "Test Device", connectionType: .wifi)
            state.selectedDevice = device
            let cleared = LocationSessionIdentity(
                stableDeviceID: device.id, transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 3
            )
            state.locationSessionCoordinator.connectionReady(cleared)

            await injector.setShouldBlockClear(true)
            let clear = Task { await state.clearLocation() }
            try await injector.waitForClearEntered()
            state.submitLocationBridgeEvent(.sessionLost(nil, reason: "Location endpoint replaced"))
            let probesBefore = source.statusCallCount
            await injector.releaseClear()
            await clear.value

            XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle, "\(status)")
            XCTAssertNil(state.moveBlockedByClear, "\(status)")
            XCTAssertGreaterThan(source.statusCallCount, probesBefore, "the helper connection is probed (\(status))")
            switch status {
            case .connected:
                guard case .ready(let identity) = state.locationSessionCoordinator.state.connection else {
                    XCTFail("a live helper connection is Ready, got \(state.locationSessionCoordinator.state.connection)")
                    continue
                }
                XCTAssertEqual(identity.stableDeviceID, device.id)
                XCTAssertEqual(identity.transport, .wifi)
                XCTAssertGreaterThan(identity.generation, cleared.generation)
            case .notConnected:
                guard case .failed = state.locationSessionCoordinator.state.connection else {
                    XCTFail("a dead connection stays Lost, got \(state.locationSessionCoordinator.state.connection)")
                    continue
                }
            }
        }
    }

    func testANewerLossDuringThePostClearProbeKeepsTheConnectionLost() async throws {
        // The post-Clear probe can answer "connected" just before the link dies. A loss
        // the health monitor or the bridge reports while that probe is out is newer than
        // the one being repaired: the connection must stay Lost, not turn Ready on a dead
        // link (review 2026-11-01, issue 1).
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .connected
        let injector = FakeLocationInjector()
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: source
        )
        let device = Device(id: "00008130-0011223344556677", displayName: "Test Device", connectionType: .wifi)
        state.selectedDevice = device
        state.locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: device.id, transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 3
        ))

        await injector.setShouldBlockClear(true)
        let clear = Task { await state.clearLocation() }
        try await injector.waitForClearEntered()
        state.submitLocationBridgeEvent(.sessionLost(nil, reason: "Location endpoint replaced"))
        let gate = ProbeGate()
        source.statusGate = { await gate.hold() }
        await injector.releaseClear()
        await waitFor({ gate.entered }, "probe gate entered")
        // The newer loss lands while the probe is out.
        state.locationSessionCoordinator.connectionLost(reason: "Health check failed")
        source.statusGate = nil
        gate.release()
        await clear.value

        // The newer loss arrived after the Clear committed: no receipt is held, and the
        // coordinator's own loss rule (an idle phase becomes uncertain with no receipt)
        // applies; nothing claims a location.
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertFalse(state.locationPresentation.isSpoofing)
        XCTAssertEqual(
            state.locationSessionCoordinator.state.connection,
            .failed("Health check failed"),
            "a loss newer than the probe stays reported"
        )
    }

    func testClearAndQuitDoesNotWaitForThePostClearConnectionProbe() async throws {
        // Quit shuts the helper down right after its Clear: probing the connection it is
        // about to close only delayed quit by up to 8 s (review 2026-11-01, issue 2).
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: source,
            tunnelQuitController: tunnel
        )
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        XCTAssertNotNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)

        await fake.setShouldBlockClear(true)
        let quit = Task { await state.prepareForQuit(.clearAndQuit) }
        try await fake.waitForClearEntered()
        // A loss while the quit Clear is out is what made the probe run.
        state.submitLocationBridgeEvent(.sessionLost(nil, reason: "Location endpoint replaced"))
        let probesBefore = source.statusCallCount
        await fake.releaseClear()
        let result = await quit.value

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.statusCallCount, probesBefore, "the quit Clear does not probe the connection")
        XCTAssertEqual(source.shutdownCallCount, 1)
        XCTAssertEqual(tunnel.stopCallCount, 1)
    }

    func testALossDuringAFailedClearKeepsMoveBlockedAndARetryReachesTheInjector() async throws {
        // A loss during Clear fails only the connection; a Clear that then fails leaves
        // the location unconfirmed. The GUI must say so on both dimensions, keep Move
        // blocked, and let the next Clear press reach the injector (review 2026-11-01,
        // issue 5).
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .notConnected("no route to host")
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: source
        )
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        let receipt = try XCTUnwrap(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)

        await fake.setShouldBlockClear(true)
        await fake.setShouldFailClear(true)
        let clearing = Task { await state.clearLocation() }
        try await fake.waitForClearEntered()
        state.submitLocationBridgeEvent(.sessionLost(nil, reason: "Location endpoint replaced"))
        await fake.releaseClear()
        await clearing.value

        guard case .failed = state.locationSessionCoordinator.state.application else {
            return XCTFail("a failed Clear leaves the application Failed, got \(state.locationSessionCoordinator.state.application)")
        }
        guard case .failed = state.locationSessionCoordinator.state.connection else {
            return XCTFail("the loss stays reported, got \(state.locationSessionCoordinator.state.connection)")
        }
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, receipt)
        XCTAssertFalse(state.locationPresentation.isSpoofing, "an unconfirmed Clear never claims a held location")
        XCTAssertFalse(state.locationPresentation.canMove)
        XCTAssertEqual(state.moveBlockedByClear, .clearUnresolved)
        XCTAssertFalse(state.canStartSimulation)

        await fake.setShouldBlockClear(false)
        await fake.setShouldFailClear(false)
        await state.clearLocation()

        let clears = await fake.calls().filter { call in
            if case .clear = call { return true }
            return false
        }
        XCTAssertEqual(clears.count, 2, "the retry reaches the injector")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNil(state.moveBlockedByClear)
    }

    // MARK: Clear of a session this Mac does not hold (live 2026-11-02)

    private let wifiPhone = Device(
        id: "00008130-0011223344556677", displayName: "Test Device", connectionType: .wifi
    )

    private func makeTrackerBackedState(
        injector: TrackerBackedClearInjector,
        source: FakeManagedLocationSessionSource
    ) -> AppState {
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: source
        )
        state.isTunneldRunning = true
        state.activeMode = .teleport
        return state
    }

    /// Discovery dropped and re-listed the phone: the selection observer publishes a
    /// provisional Ready session (unresolved endpoint, last receipt's generation + 1).
    private func reselect(_ device: Device, in state: AppState) async throws -> LocationSessionIdentity {
        state.selectDevice(device)
        return try await awaitReadyIdentity(in: state)
    }

    private func assertMoveIsNotBlockedAndReachesTheInjector(
        _ state: AppState,
        _ injector: TrackerBackedClearInjector,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertNil(state.moveBlockedByClear, file: file, line: line)
        let appliesBefore = await injector.appliedCount()
        state.stageLocation(second, for: .teleport)
        await state.startSimulation()
        let appliesAfter = await injector.appliedCount()
        XCTAssertEqual(appliesAfter, appliesBefore + 1, "Move reaches the injector", file: file, line: line)
        XCTAssertTrue(
            state.locationSessionCoordinator.state.application.isActive,
            "Move applies, got \(state.locationSessionCoordinator.state.application)", file: file, line: line
        )
    }

    func testAClearAfterALossOfAProvisionalSessionTheMacNeverHeldDoesNotWedgeMove() async throws {
        // Live 2026-11-02 12:13-15:28: the phone left Wi-Fi (health failed, recovery
        // exhausted); discovery re-listed it and the selection observer published a
        // provisional Ready session (generation 2, unresolved) while the bridge's tracker
        // was on a newer generation from the recovery attempts. Every Clear was refused
        // before the helper (staleAcknowledgement), stored an unresolved Clear, and Move
        // stayed blocked for three hours.
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .notConnected("not connected")
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)

        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.stageLocation(first, for: .teleport)
        await state.startSimulation()
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)

        state.locationSessionCoordinator.connectionLost(reason: "Health check failed")
        await injector.resolveFailedRecoveryAttempt(wifiPhone.id, transport: .wifi, generation: 2)
        await injector.resolveFailedRecoveryAttempt(wifiPhone.id, transport: .wifi, generation: 3)
        let provisional = try await reselect(wifiPhone, in: state)
        XCTAssertEqual(provisional.generation, 2)
        XCTAssertEqual(provisional.endpointClass, .unresolved)
        XCTAssertTrue(state.locationPresentation.canClear)

        let appliesBeforeClear = await injector.appliedCount()
        await state.clearLocation()

        let refused = await injector.refusedClearCount
        let helperClears = await injector.helperClearCount
        let appliesAfterClear = await injector.appliedCount()
        XCTAssertEqual(refused, 1, "the tracker refused the provisional session")
        XCTAssertEqual(helperClears, 0)
        XCTAssertEqual(appliesAfterClear, appliesBeforeClear, "a Clear applies nothing")
        XCTAssertEqual(source.clearOverConnectionCallCount, 0, "the helper holds no connection to clear over")
        XCTAssertEqual(source.disconnectCallCount, 1, "the helper confirms it holds nothing for the phone")
        XCTAssertEqual(state.statusMessage, AppState.clearConnectionNotLiveText)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertFalse(state.locationPresentation.isSpoofing, "nothing is claimed held")
        guard case .uncertain(nil, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("unconfirmed on the phone: Uncertain, no receipt; got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertTrue(state.locationPresentation.canClear, "Clear stays available for after a reconnect")
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    func testAClearAfterARelaunchWithNoTrackerSessionClearsOverTheHelpersOpenConnection() async throws {
        // Live 2026-11-02 12:43: after a relaunch the bridge's tracker holds nothing; the
        // selection observer publishes generation 1 and a loss and re-listing follow.
        // Clear was refused (missingSession) and wedged Move. The managed helper survives
        // a relaunch and is the only holder of a DVT session: with a live connection to the
        // phone it clears over it, and that confirmed Clear is device truth.
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .connected
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)

        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        let provisional = try await reselect(wifiPhone, in: state)
        XCTAssertEqual(provisional.generation, 1)

        await state.clearLocation()

        let refused = await injector.refusedClearCount
        let applies = await injector.appliedCount()
        XCTAssertEqual(refused, 1)
        XCTAssertEqual(applies, 0, "a Clear applies nothing")
        XCTAssertEqual(source.clearOverConnectionCallCount, 1, "the helper clears over its open connection")
        XCTAssertEqual(source.disconnectCallCount, 0, "a live connection is kept (closing it fails the tunnel's health probe)")
        XCTAssertEqual(state.statusMessage, "Location cleared")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    func testAHelperFailureClearingAnUnheldSessionStaysUnresolvedAndTheRetryReachesTheHelper() async throws {
        // A genuine helper-side failure keeps the existing rule: the Clear is unresolved
        // and Move stays blocked. The retry must reach the helper again, never be refused
        // on this Mac forever.
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .connected
        source.clearOverConnectionError = PersistentLocationBridge.PersistentBridgeError.bridgeError("DVT timeout")
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        _ = try await reselect(wifiPhone, in: state)

        await state.clearLocation()

        XCTAssertEqual(state.moveBlockedByClear, .clearUnresolved)
        guard case .failed = state.locationSessionCoordinator.state.application else {
            return XCTFail("a failed helper Clear is Failed, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertTrue(state.statusMessage?.hasSuffix("Press Clear again.") ?? false, state.statusMessage ?? "nil")

        source.clearOverConnectionError = nil
        await state.clearLocation()

        XCTAssertEqual(source.clearOverConnectionCallCount, 2, "the retry reaches the helper")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    private func waitFor(
        _ condition: () async -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("timed out waiting: \(message)", file: file, line: line)
    }

    /// Review 2026-11-02-163337 issue 1: Clear captured no session (the connection had
    /// failed), and while it drained an in-flight apply the selection observer published
    /// a provisional Ready. The coordinator cleared that session, the tracker refused it
    /// (noHeldSession), and nothing committed the phase out of `.clearing`: Clear
    /// disabled, Move refused, until Stop Tunnel or a relaunch.
    private func runClearWithAProvisionalReadyPublishedDuringTheDrain(
        helperConnection: HelperConnectionStatus
    ) async throws -> (AppState, TrackerBackedClearInjector, FakeManagedLocationSessionSource) {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = helperConnection
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)

        await injector.holdNextApply()
        state.stageLocation(first, for: .teleport)
        let move = Task { await state.startSimulation() }
        await waitFor({ await injector.isHoldingAnApply() }, "the Move's apply is in flight")
        state.locationSessionCoordinator.connectionLost(reason: "Health check failed")
        guard case .failed = state.locationSessionCoordinator.state.connection else {
            XCTFail("the connection failed before Clear, got \(state.locationSessionCoordinator.state.connection)")
            return (state, injector, source)
        }

        let clear = Task { await state.clearLocation() }
        await waitFor({ state.moveBlockedByClear == .clearInProgress }, "Clear is draining")
        let provisional = try await reselect(wifiPhone, in: state)
        XCTAssertEqual(provisional.endpointClass, .unresolved)
        await injector.releaseHeldApply()
        await clear.value
        await move.value

        let refused = await injector.refusedClearCount
        XCTAssertEqual(refused, 1, "the coordinator cleared the provisional session and the tracker refused it")
        XCTAssertNotEqual(
            state.locationSessionCoordinator.state.application, .clearing,
            "every exit from Clear leaves the phase off Clearing"
        )
        XCTAssertNil(state.moveBlockedByClear, "Move is not refused")
        return (state, injector, source)
    }

    func testAProvisionalReadyPublishedDuringTheClearDrainEndsTheConnectionInsteadOfWedgingClearing() async throws {
        let (state, injector, source) = try await runClearWithAProvisionalReadyPublishedDuringTheDrain(
            helperConnection: .notConnected("not connected")
        )
        XCTAssertEqual(source.disconnectCallCount, 1, "the helper was asked about the session the coordinator cleared")
        XCTAssertEqual(state.statusMessage, AppState.clearConnectionNotLiveText)
        guard case .uncertain(nil, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Uncertain, no receipt; got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertTrue(state.locationPresentation.canClear)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    func testAProvisionalReadyPublishedDuringTheClearDrainClearsOverTheHelpersLiveConnection() async throws {
        let (state, injector, source) = try await runClearWithAProvisionalReadyPublishedDuringTheDrain(
            helperConnection: .connected
        )
        XCTAssertEqual(source.clearOverConnectionCallCount, 1)
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    /// Review issue 3: the helper did not confirm it closed the dead connection. The Clear
    /// is unresolved and Move is blocked; the retry reaches the helper again.
    func testAnUnconfirmedHelperDisconnectLeavesTheClearUnresolvedAndTheRetryReachesTheHelper() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.connectionStatus = .notConnected("not connected")
        source.disconnectConfirms = false
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        _ = try await reselect(wifiPhone, in: state)

        await state.clearLocation()

        XCTAssertEqual(source.disconnectCallCount, 1)
        XCTAssertEqual(state.moveBlockedByClear, .clearUnresolved)
        guard case .failed = state.locationSessionCoordinator.state.application else {
            return XCTFail("an unconfirmed close is a failed Clear, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertTrue(state.statusMessage?.hasSuffix("Press Clear again.") ?? false, state.statusMessage ?? "nil")
        let appliesBefore = await injector.appliedCount()
        state.stageLocation(second, for: .teleport)
        await state.startSimulation()
        let appliesAfter = await injector.appliedCount()
        XCTAssertEqual(appliesAfter, appliesBefore, "Move stays blocked by the unresolved Clear")

        source.disconnectConfirms = true
        await state.clearLocation()

        XCTAssertEqual(source.disconnectCallCount, 2, "the retry reaches the helper again")
        guard case .uncertain(nil, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Uncertain, no receipt; got \(state.locationSessionCoordinator.state.application)")
        }
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    /// Review issue 2: this app session never started or adopted the helper, so its
    /// probe and disconnect answer without asking anyone. Clear first tries the
    /// unprivileged start/adopt; when that fails while a helper record lists a held
    /// session, nobody confirmed anything and the GUI must not claim the connection ended.
    func testAClearThatCannotReachARecordedHelperSessionSaysSoInsteadOfClaimingTheConnectionEnded() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.isHelperRunning = false
        source.startError = PersistentLocationBridge.PersistentBridgeError.processStartFailed("identity mismatch")
        source.hasRecordedHeldSessions = true
        source.connectionStatus = .notConnected("location helper is not running")
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        _ = try await reselect(wifiPhone, in: state)
        let startsBefore = source.startCallCount
        let probesBefore = source.statusCallCount

        await state.clearLocation()

        XCTAssertEqual(source.startCallCount, startsBefore + 1, "Clear tries the unprivileged start/adopt first")
        XCTAssertEqual(source.statusCallCount, probesBefore, "no probe of a helper this session does not run")
        XCTAssertEqual(source.disconnectCallCount, 0, "no disconnect that answers without I/O")
        XCTAssertNotEqual(state.statusMessage, AppState.clearAfterConnectionEndedText)
        guard case .failed(let reason) = state.locationSessionCoordinator.state.application else {
            return XCTFail("unconfirmed: a failed Clear, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertEqual(reason, AppState.clearHelperUnreachableText)
        XCTAssertTrue(state.statusMessage?.contains("Quit and reopen PathChanger, then Clear.") ?? false, state.statusMessage ?? "nil")
        XCTAssertFalse(state.statusMessage?.contains("Press Clear again") ?? true, "the advice is the reopen, not a retry")
        XCTAssertEqual(state.moveBlockedByClear, .clearUnresolved)
    }

    func testAClearWithNoHelperAndNoRecordedSessionEndsWithoutHelperIO() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.isHelperRunning = false
        source.startError = PersistentLocationBridge.PersistentBridgeError.pythonNotFound
        source.hasRecordedHeldSessions = false
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        _ = try await reselect(wifiPhone, in: state)
        let startsBefore = source.startCallCount
        let probesBefore = source.statusCallCount

        await state.clearLocation()

        XCTAssertEqual(source.startCallCount, startsBefore + 1)
        XCTAssertEqual(source.statusCallCount, probesBefore)
        XCTAssertEqual(source.disconnectCallCount, 0)
        XCTAssertEqual(state.statusMessage, AppState.clearAfterConnectionEndedText)
        guard case .uncertain(nil, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("Uncertain, no receipt; got \(state.locationSessionCoordinator.state.application)")
        }
        await assertMoveIsNotBlockedAndReachesTheInjector(state, injector)
    }

    func testAClearAdoptsTheHelperBeforeProbingWhenThisSessionHadNotStartedIt() async throws {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.isHelperRunning = false
        source.hasRecordedHeldSessions = true
        source.connectionStatus = .connected
        let injector = TrackerBackedClearInjector()
        let state = makeTrackerBackedState(injector: injector, source: source)
        state.selectDevice(wifiPhone)
        _ = try await awaitReadyIdentity(in: state)
        state.locationSessionCoordinator.connectionLost(reason: "Selected device lost")
        let provisional = try await reselect(wifiPhone, in: state)

        await state.clearLocation()

        XCTAssertTrue(source.isHelperRunning, "the unprivileged start/adopt ran")
        XCTAssertEqual(source.clearOverConnectionCallCount, 1, "the adopted helper cleared over its connection")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        // Review issue 4: the helper's recent_results row carries the GUI session's
        // generation, so it lines up with the "[Clear] Start: generation=" log line.
        XCTAssertEqual(source.clearOverConnectionGenerations, [provisional.generation])
    }

    /// Review issue 5: a probe that timed out leads to closing a connection that may only
    /// have been slow; that line must be distinct so a later tunnel error can be traced.
    func testClosingAfterATimedOutProbeIsLoggedDistinctly() {
        let timedOut = AppState.unheldClearClosingLogLine(
            for: .notConnected(PersistentLocationBridge.PersistentBridgeError.timeout.localizedDescription)
        )
        XCTAssertEqual(
            timedOut,
            "[Clear] Probe did not answer (timed out); closing the helper's connection, which ends any location held over it"
        )
        let dead = AppState.unheldClearClosingLogLine(for: .notConnected("not connected"))
        XCTAssertFalse(dead.contains("timed out"), dead)
        XCTAssertTrue(dead.contains("closing"), dead)
    }

    func testARestoreRefusedForAnOwnedOperationNeverReachesTheAdapter() async throws {
        // The restore refused a session this app was already applying only after
        // `adoptManagedSession` had written the stale receipt into the adapter's
        // generation tracker: adapter and coordinator disagreed (review 2026-11-01,
        // issue 4). An owned operation is refused before the adapter call.
        let injector = AdoptionRecordingLocationInjector()
        let state = makeState(locationInjector: injector)
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 9,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 37.33182, longitude: -122.03118),
            acknowledgedAt: 1_725_000_000
        )
        state.selectedDevice = device
        state.locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: device.id, transport: .usb, endpointClass: .unresolved, generation: 1
        ))
        state.locationSessionCoordinator.select(first, mode: .teleport)
        let request = try state.locationSessionCoordinator.beginApplication()

        let restored = await state.restoreManagedHelperSession(session, helperID: UUID(), for: device)

        XCTAssertFalse(restored)
        XCTAssertTrue(injector.adoptedReceipts.isEmpty, "a refused restore must not adopt in the adapter")
        guard case .applying(let requestID, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("the owned application survives, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertEqual(requestID, request.id)
    }

    private func makeGatedRestoreFixture() -> (
        AppState, AdoptionRecordingLocationInjector, ProbeGate, Device, ManagedLocationHelperSession
    ) {
        let injector = AdoptionRecordingLocationInjector()
        let gate = ProbeGate()
        injector.adoptionGate = { await gate.hold() }
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        )
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 9,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 37.33182, longitude: -122.03118),
            acknowledgedAt: 1_725_000_000
        )
        state.selectedDevice = device
        state.locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: device.id, transport: .usb, endpointClass: .unresolved, generation: 1
        ))
        return (state, injector, gate, device, session)
    }

    func testAClearDuringTheAdapterAdoptionRefusesTheRestoreAndAbandonsTheAdoption() async throws {
        // A Clear that starts while `adoptManagedSession` is out makes the restore refuse
        // after the adapter already wrote the record's receipt into its generation
        // tracker. The adapter must forget that adoption, or adapter and coordinator
        // disagree about the session a later Clear validates against (review 2026-11-01,
        // issue 4).
        let (state, injector, gate, device, session) = makeGatedRestoreFixture()
        let helperID = UUID()

        let restore = Task { await state.restoreManagedHelperSession(session, helperID: helperID, for: device) }
        await waitFor({ gate.entered }, "probe gate entered")
        await state.clearLocation()
        XCTAssertEqual(state.statusMessage, "Location cleared")
        gate.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        let adopted = try XCTUnwrap(injector.adoptedReceipts.first)
        XCTAssertEqual(injector.abandonedReceipts.count, 1, "the refused adoption is undone in the adapter")
        XCTAssertEqual(injector.abandonedReceipts.first?.0, adopted.0)
        XCTAssertEqual(injector.abandonedReceipts.first?.1, device.id)
    }

    func testAnOperationBegunDuringTheAdapterAdoptionRefusesTheRestoreAndAbandonsTheAdoption() async throws {
        let (state, injector, gate, device, session) = makeGatedRestoreFixture()

        let restore = Task { await state.restoreManagedHelperSession(session, helperID: UUID(), for: device) }
        await waitFor({ gate.entered }, "probe gate entered")
        state.locationSessionCoordinator.select(first, mode: .teleport)
        let request = try state.locationSessionCoordinator.beginApplication()
        gate.release()
        let restored = await restore.value

        XCTAssertFalse(restored)
        guard case .applying(let requestID, _) = state.locationSessionCoordinator.state.application else {
            return XCTFail("the owned application survives, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertEqual(requestID, request.id)
        let adopted = try XCTUnwrap(injector.adoptedReceipts.first)
        XCTAssertEqual(injector.abandonedReceipts.count, 1, "the refused adoption is undone in the adapter")
        XCTAssertEqual(injector.abandonedReceipts.first?.0, adopted.0)
        XCTAssertEqual(injector.abandonedReceipts.first?.1, device.id)
    }

    /// Adopts, abandons and clears through the real `LocationSessionGenerationTracker`
    /// as `DevLocationBridge` does. Its Clear waits until the refused restore abandoned
    /// its adoption, the order AppState allows: the Clear counter bump that refuses the
    /// restore comes before the Clear reaches the adapter (review 2026-11-01 issue 8).
    @MainActor
    private final class TrackerBackedRestoreInjector: LocationInjecting {
        private var tracker = LocationSessionGenerationTracker()
        let adoptionGate = ProbeGate()
        private(set) var abandonCount = 0
        private(set) var clearCount = 0
        private var abandonWaiter: CheckedContinuation<Void, Never>?

        func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt {
            throw LocationInjectionError.injectionFailed("Apply is not used by this restoration test")
        }

        func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws {
            guard let session else { throw LocationInjectionError.injectionFailed("no session") }
            if abandonCount == 0 {
                await withCheckedContinuation { abandonWaiter = $0 }
            }
            try tracker.beginClear(session)
            clearCount += 1
            try tracker.completeClear(session)
        }

        func adoptManagedSession(receipt: LocationInjectionReceipt, stableDeviceID: String) async throws {
            try tracker.restore(receipt: receipt, stableDeviceID: stableDeviceID)
            await adoptionGate.hold()
        }

        func abandonAdoptedSession(_ receipt: LocationInjectionReceipt, stableDeviceID: String) async {
            tracker.abandon(receipt: receipt, stableDeviceID: stableDeviceID)
            abandonCount += 1
            abandonWaiter?.resume()
            abandonWaiter = nil
        }
    }

    func testAClearOfTheRestoredSessionAfterItsAdoptionWasAbandonedReachesTheHelper() async throws {
        // The coordinator still holds the helper record's identity as Ready (an earlier
        // adoption). A restore of that record is out in the adapter when the user presses
        // Clear: the Clear counter bump refuses the restore, which abandons the adoption
        // before the Clear enters the adapter. The Clear of that identity must still reach
        // the helper; refusing it stored it as unresolved and every retry failed the same
        // way (review 2026-11-01 issue 8, the Clear-wedge class).
        let injector = TrackerBackedRestoreInjector()
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        )
        let device = Device(
            id: "00008130-0011223344556677",
            displayName: "Test Device",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "27.0"
        )
        let session = ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(device.id),
            requestID: UUID().uuidString,
            sessionGeneration: 9,
            physicalTransport: "usb",
            actualChannel: "explicitRSD",
            endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 37.33182, longitude: -122.03118),
            acknowledgedAt: 1_725_000_000
        )
        let restoredIdentity = LocationSessionIdentity(
            stableDeviceID: device.id, transport: .usb, endpointClass: .remoteServiceDiscovery, generation: 9
        )
        state.selectedDevice = device
        state.locationSessionCoordinator.connectionReady(restoredIdentity)

        let restore = Task { await state.restoreManagedHelperSession(session, helperID: UUID(), for: device) }
        await waitFor({ injector.adoptionGate.entered }, "adoption gate entered")
        let clear = Task { await state.clearLocation(reconcilingConnection: false) }
        await waitFor({ state.moveBlockedByClear != nil }, "Clear blocks Move")
        injector.adoptionGate.release()
        let restored = await restore.value
        await clear.value

        XCTAssertFalse(restored)
        XCTAssertEqual(injector.abandonCount, 1, "the refused adoption is undone in the adapter")
        XCTAssertEqual(injector.clearCount, 1, "the Clear reached the helper")
        XCTAssertEqual(state.statusMessage, "Location cleared")
        XCTAssertNil(state.moveBlockedByClear, "no unresolved Clear blocks Move")
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
    }

    func testStoppingTheTunnelEndsTheHeldLocationTruthfully() async throws {
        // Closing the helper connection ends the held DVT session: once the helper
        // confirms the close, the app must say so (not "uncertain"), keep the desired
        // spot, and not ask Preserve/Clear at quit.
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnelController = FakeTunnelQuitController()
        let stateTunnel: FakeTunnelQuitController? = tunnelController
        let (state, session) = makeAcknowledgementState(
            injector: fake, mode: .teleport, managedSessionSource: source,
            tunnelQuitController: tunnelController
        )
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)

        let tunnel = try XCTUnwrap(stateTunnel)
        tunnel.helperStop = Task { true }
        state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        for _ in 0..<50 where state.locationSessionCoordinator.state.application != .idle {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, first)
        XCTAssertFalse(state.isSimulating)
        XCTAssertFalse(state.requiresLocationQuitDecision)
    }

    func testStopWithoutAConfirmedHelperCloseLeavesTheLocationUncertain() async throws {
        // If nothing confirms the connection closed (daemon tunnel, failed disconnect),
        // claiming "back on real location" would be false: report it uncertain.
        let fake = FakeLocationInjector()
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(
            injector: fake, mode: .teleport,
            managedSessionSource: FakeManagedLocationSessionSource(helperID: UUID(), sessions: []),
            tunnelQuitController: tunnel
        )
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        tunnel.helperStop = Task { false }

        state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        for _ in 0..<50 {
            if case .uncertain = state.locationSessionCoordinator.state.application { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        guard case .uncertain = state.locationSessionCoordinator.state.application else {
            return XCTFail("expected uncertain, got \(state.locationSessionCoordinator.state.application)")
        }
        XCTAssertTrue(state.locationSessionCoordinator.state.lastAcknowledgedReceipt != nil && state.statusMessage == AppState.tunnelStopCloseSentMessage, "receipt kept; D6 says the close was sent, not confirmed")
    }

    func testAddRouteWaypointAppendsWithoutInjecting() {
        let state = makeState()

        state.addRouteWaypoint(first)
        state.addRouteWaypoint(second)

        XCTAssertEqual(state.currentRoute, [first, second])
        XCTAssertEqual(state.targetLocation, second)
        XCTAssertFalse(state.isSimulating)
    }

    func testRemoveLastRouteWaypoint() {
        let state = makeState()
        state.addRouteWaypoint(first)
        state.addRouteWaypoint(second)

        state.removeLastRouteWaypoint()

        XCTAssertEqual(state.currentRoute, [first])
        XCTAssertEqual(state.routeProgress, 0)
    }

    func testClearRouteEmptiesWaypoints() {
        let state = makeState()
        state.addRouteWaypoint(first)
        state.addRouteWaypoint(second)
        state.routeProgress = 0.4

        state.clearRoute()

        XCTAssertTrue(state.currentRoute.isEmpty)
        XCTAssertEqual(state.routeProgress, 0)
    }

    func testStartSimulationWithoutDeviceDoesNotMarkSimulating() async {
        let state = makeState()
        state.activeMode = .route
        state.addRouteWaypoint(first)
        state.addRouteWaypoint(second)

        await state.startSimulation()

        XCTAssertFalse(state.isSimulating)
    }

    func testStartSimulationRouteWithoutTwoSpotsSetsError() async {
        let state = makeState()
        state.selectedDevice = Device(id: "00000000-0000000000000000", displayName: "Test")
        state.isTunneldRunning = true
        state.activeMode = .route
        state.addRouteWaypoint(first)

        await state.startSimulation()

        XCTAssertEqual(state.lastError, "Add at least two spots on the map")
        XCTAssertFalse(state.isSimulating)
    }

    func testStartSimulationJoystickWithoutStartSetsError() async {
        let state = makeState()
        state.selectedDevice = Device(id: "00000000-0000000000000000", displayName: "Test")
        state.isTunneldRunning = true
        state.activeMode = .joystick

        await state.startSimulation()

        XCTAssertEqual(state.lastError, "Tap the map to set a starting location")
        XCTAssertFalse(state.isSimulating)
    }

    func testUpdateJoystickDirectionStoresVector() {
        let state = makeState()
        let direction = CGPoint(x: 0.4, y: -0.6)

        state.updateJoystickDirection(direction)

        XCTAssertEqual(state.joystickDirection.x, direction.x, accuracy: 1e-9)
        XCTAssertEqual(state.joystickDirection.y, direction.y, accuracy: 1e-9)
    }

    func testStageTeleportUpdatesTargetWithoutStartingSimulation() {
        let state = makeState()

        state.stageLocation(first, for: .teleport)

        XCTAssertEqual(state.targetLocation, first)
        XCTAssertEqual(state.currentRoute, [first])
        XCTAssertFalse(state.isSimulating)
        XCTAssertNil(state.currentLocation)
    }

    func testStageJumpAppendsWithoutStartingSimulation() {
        let state = makeState()

        state.stageLocation(first, for: .jump)
        state.stageLocation(second, for: .jump)

        XCTAssertEqual(state.currentRoute, [first, second])
        XCTAssertEqual(state.targetLocation, second)
        XCTAssertFalse(state.isSimulating)
    }

    func testHistoryEligibilityRequiresConnectionAndValidPlan() {
        let accepted = SimulationStartPlan.teleport(first)
        let rejected = SimulationStartPlan.failed("No target")

        XCTAssertTrue(LocationHistoryPolicy.shouldRecord(canStartSimulation: true, plan: accepted))
        XCTAssertFalse(LocationHistoryPolicy.shouldRecord(canStartSimulation: false, plan: accepted))
        XCTAssertFalse(LocationHistoryPolicy.shouldRecord(canStartSimulation: true, plan: rejected))
    }

    func testMockTravelSpeedsMatchCanonicalValues() {
        let state = makeState()

        XCTAssertEqual(state.mockMetersPerSecond(for: .walking), 1.6)
        XCTAssertEqual(state.mockMetersPerSecond(for: .cycling), 5.4)
        XCTAssertEqual(state.mockMetersPerSecond(for: .fast), 11.2)
        XCTAssertEqual(state.mockMetersPerSecond(for: .driving), 15.6)
    }

    func testTunnelTargetUsesSelectedUDIDWhenAlreadyCanonical() {
        let state = makeState()
        let udid = "00000000-0000000000000001"
        state.selectedDevice = Device(
            id: udid,
            displayName: "🖇️ (iOS 27.0)",
            connectionType: .wifi,
            productType: "iPhone16,2",
            productVersion: "27.0",
            deviceName: "🖇️"
        )

        XCTAssertEqual(state.tunnelTargetDeviceId(), udid)
    }

    func testTunnelTargetFallsBackToMatchingDiscoveredUDID() {
        let state = makeState()
        let udid = "00000000-0000000000000001"
        state.selectedDevice = Device(
            id: "192.0.2.138",
            displayName: "🖇️ (iOS 27.0)",
            connectionType: .wifi,
            productType: "iPhone16,2",
            productVersion: "27.0",
            deviceName: "🖇️"
        )
        state.availableDevices = [
            state.selectedDevice!,
            Device(
                id: udid,
                displayName: "🖇️ (iOS 27.0)",
                connectionType: .wifi,
                productType: "iPhone16,2",
                productVersion: "27.0",
                deviceName: "🖇️"
            ),
        ]

        XCTAssertEqual(state.tunnelTargetDeviceId(), udid)
    }

    func testTunnelTargetFallsBackToSingleVisibleUDID() {
        let state = makeState()
        let udid = "00000000-0000000000000001"
        state.selectedDevice = Device(
            id: "2001:db8:600:ac13:1839:d9a8:fd2b:a7ad",
            displayName: "Paired iOS Device",
            connectionType: .wifi
        )
        state.availableDevices = [
            state.selectedDevice!,
            Device(id: udid, displayName: "Paired iOS Device", connectionType: .wifi),
        ]

        XCTAssertEqual(state.tunnelTargetDeviceId(), udid)
    }

    // MARK: - Task 3: Location Session Model Tests

    @MainActor
    func testCooldownCannotCreateFalseActiveState() {
        let state = makeState()
        let target = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)

        state.locationSessionCoordinator.select(target, mode: .teleport)

        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, target)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
    }


    private func makeAcknowledgementState(
        injector: FakeLocationInjector,
        mode: AppMode,
        managedSessionSource: (any ManagedLocationSessionSource)? = nil,
        deviceManager: DeviceManager? = nil,
        tunnelQuitController: (any TunnelQuitControlling)? = nil,
        tunnel: FakeReconnectTunnel? = nil
    ) -> (AppState, LocationSessionIdentity) {
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: managedSessionSource,
            deviceManager: deviceManager,
            tunnelQuitController: tunnelQuitController,
            // Off: nothing reopens the tunnel by itself; the tests read what was asked of it.
            tunnelAutoReconnect: tunnel.map { fake in
                TunnelAutoReconnectEnvironment(isEnabled: false, tunnel: fake, sleeper: ControlledReconnectSleeper(),
                                               now: { Date(timeIntervalSinceReferenceDate: 0) })
            }
        )
        state.selectedDevice = Device(id: "ack-device", displayName: "Ack Device", connectionType: .usb)
        state.isTunneldRunning = true
        state.activeMode = mode
        let session = LocationSessionIdentity(
            stableDeviceID: "ack-device",
            transport: .usb,
            endpointClass: .direct,
            generation: 1
        )
        state.locationSessionCoordinator.connectionReady(session)
        return (state, session)
    }

    // G5 H6/D5: Retry Disconnect from the pill. A confirmed close of the held device's connection ends
    // the location; an unconfirmed outcome changes nothing.
    func testAConfirmedRetryDisconnectEndsTheHeldLocationAndAnUnconfirmedOneKeepsIt() async throws {
        let quit = FakeTunnelQuitController()
        let (state, _) = makeAcknowledgementState(injector: FakeLocationInjector(), mode: .teleport, tunnelQuitController: quit)
        state.statusMessage = "before"

        quit.retryOutcome = .failed(["ack-device"])
        await state.retryStopDisconnect()
        XCTAssertEqual(quit.retryCalls, 1)
        XCTAssertEqual(state.statusMessage, AppState.tunnelStopCloseSentMessage, "D6: an unconfirmed Retry claimed the location ended")

        quit.retryOutcome = .confirmed(["ack-device"])
        await state.retryStopDisconnect()
        XCTAssertEqual(quit.retryCalls, 2)
        XCTAssertEqual(state.statusMessage, AppState.tunnelStoppedByClosingMessage)
        XCTAssertNil(state.simulation.currentLocation)    }

    func testCancelQuitPerformsNoManagedHelperOperation() async {
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuit(.cancel)

        XCTAssertEqual(result, .cancel)
        XCTAssertEqual(source.startCallCount, 0)
        XCTAssertEqual(source.refreshCallCount, 0)
        XCTAssertEqual(source.shutdownCallCount, 0)
        XCTAssertEqual(tunnel.stopCallCount, 0)
        XCTAssertEqual(tunnel.retainCallCount, 0)
    }

    func testQuitWithoutHeldLocationShutsDownEmptyManagedHelper() async {
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuitWithoutLocation()

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.shutdownCallCount, 1)
        // Quitting with nothing held must leave nothing running: the tunnel is
        // stopped and awaited before AppKit is told to terminate (live 2026-11-01:
        // the tunnel outlived every normal quit).
        XCTAssertEqual(tunnel.stopCallCount, 1)
        XCTAssertEqual(tunnel.retainCallCount, 0)
    }

    func testQuitStopsHelperBeforeTunnel() async {
        // The helper's DVT session rides the tunnel; stop it first.
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        var helperShutdownsWhenTunnelStopped: Int?
        tunnel.onStop = { helperShutdownsWhenTunnelStopped = source.shutdownCallCount }
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        _ = await state.prepareForQuitWithoutLocation()

        XCTAssertEqual(helperShutdownsWhenTunnelStopped, 1)
    }

    /// Live 2026-11-03: a location held over the helper's RemotePairing lane ended 0.85 s
    /// after the app that launched the helper exited. Preserve and Quit cannot keep a
    /// location held over a Bonjour lane (remote pairing or mobdev2), so the Quit dialog
    /// must not promise it; over the other lanes it still may.
    func testQuitKnowsALocationHeldOverABonjourLaneEndsWithTheApp() async throws {
        let cases: [(LocationDVTChannel, LocationEndpointClass, Bool)] = [
            (.remotePairingRSD, .remoteServiceDiscovery, true),
            (.mobdev2RSD, .remoteServiceDiscovery, true),
            (.userspaceRSD, .remoteServiceDiscovery, false),
            (.usbmuxDirect, .direct, false),
        ]
        for (channel, endpointClass, endsAfterQuit) in cases {
            let fake = FakeLocationInjector()
            let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
            let state = AppState(
                startBackgroundServices: false,
                locationInjector: fake,
                managedLocationSessionSource: source,
                tunnelQuitController: FakeTunnelQuitController()
            )
            state.selectedDevice = Device(id: "ack-device", displayName: "Ack Device", connectionType: .wifi)
            state.isTunneldRunning = true
            state.activeMode = .teleport
            // The helper picks its lane: the session asks for none.
            let session = LocationSessionIdentity(
                stableDeviceID: "ack-device", transport: .wifi, endpointClass: .unresolved, generation: 1
            )
            state.locationSessionCoordinator.connectionReady(session)
            state.stageLocation(first, for: .teleport)
            let application = Task { await state.startSimulation() }
            await fake.waitUntilApplicationPending()
            await fake.releaseNextApplication(
                session: session, actualChannelOverride: channel, endpointClassOverride: endpointClass
            )
            await application.value

            XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.actualChannel, channel)
            XCTAssertTrue(state.requiresLocationQuitDecision)
            XCTAssertEqual(state.preservedLocationEndsAfterQuit, endsAfterQuit, channel.rawValue)
        }
    }

    func testAnUnrestoredRecordedSessionOnABonjourLaneAlsoEndsWithTheApp() {
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash("ack-device"),
            requestID: UUID().uuidString, sessionGeneration: 3, physicalTransport: "Network",
            actualChannel: "mobdev2RSD", endpointClass: "remoteServiceDiscovery",
            coordinate: ManagedLocationHelperCoordinate(latitude: 36.3, longitude: -86.6),
            acknowledgedAt: 1_789_000_000
        )])
        source.hasRecordedHeldSessions = true
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: FakeTunnelQuitController()
        )

        XCTAssertTrue(state.requiresLocationQuitDecision)
        XCTAssertTrue(state.preservedLocationEndsAfterQuit)
    }

    func testUnrestoredPreservedSessionRequiresQuitDecision() {
        // After a Preserve relaunch the helper record still holds the location even
        // before any device is selected; a plain quit must not silently end it.
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.hasRecordedHeldSessions = true
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: FakeTunnelQuitController()
        )

        XCTAssertTrue(state.requiresLocationQuitDecision)
    }

    func testPreserveAndQuitKeepsUnrestoredSessionRunning() async {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.hasRecordedHeldSessions = true
        let tunnel = FakeTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuit(.preserveAndQuit)

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.shutdownCallCount, 0)
        XCTAssertEqual(tunnel.stopCallCount, 0)
        XCTAssertEqual(tunnel.retainCallCount, 1)
    }

    func testClearAndQuitEndsUnrestoredSessionByStoppingHelper() async {
        // Terminating the helper's held session is the real Clear for a session this
        // app session never restored (nothing for the coordinator to clear).
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.hasRecordedHeldSessions = true
        let tunnel = FakeTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: fake,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuit(.clearAndQuit)

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.shutdownCallCount, 1)
        XCTAssertEqual(tunnel.stopCallCount, 1)
    }

    // FixA-a: Clear and Quit with no connection -> clearNotSent; the receipt is kept; nothing says cleared.
    func testClearAndQuitWithoutAConnectionReportsClearNotSentAndKeepsTheReceipt() async throws {
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(injector: fake, mode: .teleport, managedSessionSource: source, tunnelQuitController: tunnel)
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        state.locationSessionCoordinator.connectionLost(reason: "test")
        let result = await state.prepareForQuit(.clearAndQuit)
        XCTAssertEqual(result, .clearNotSent(AppState.clearWithoutConnectionText))
        XCTAssertNotNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, "the receipt is not modified")
        XCTAssertNotEqual(state.statusMessage, "Location cleared")
        XCTAssertEqual(source.shutdownCallCount, 0, "nothing is shut down before the owner chooses")
        XCTAssertEqual(tunnel.stopCallCount, 0)
    }

    // FixA-f: Quit Without Clearing runs the no-location quit: the helper's supported shutdown, no Clear.
    // MA3 test correction 2026-11-23: an acknowledged location over a ready connection, so a Clear would reach the injector.
    func testQuitWithoutClearingShutsTheHelperDownWithoutAClear() async throws {
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(injector: fake, mode: .teleport, managedSessionSource: source, tunnelQuitController: tunnel)
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        XCTAssertNotNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, "ready and acknowledged before the quit")
        let result = await state.prepareForQuitWithoutLocation()
        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.shutdownCallCount, 1)
        let clears = await fake.calls().filter { if case .clear = $0 { return true }; return false }
        XCTAssertTrue(clears.isEmpty, "Quit Without Clearing sends no Clear")
    }

    func testClearAndQuitReportsUnrestoredSessionThatSurvived() async {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.hasRecordedHeldSessions = true
        source.shutdownLeavesRecordedSessions = true
        let tunnel = FakeTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuit(.clearAndQuit)

        guard case .failed = result else {
            return XCTFail("A held location that survived Clear must be reported, got \(result)")
        }
        XCTAssertEqual(tunnel.stopCallCount, 0, "the tunnel carries the surviving session")
    }

    func testQuitWithoutHeldLocationReportsTunnelThatWouldNotStop() async {
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        tunnel.stopResult = .failed("tunnel PID 4242 is still running")
        let state = AppState(
            startBackgroundServices: false,
            managedLocationSessionSource: source,
            tunnelQuitController: tunnel
        )

        let result = await state.prepareForQuitWithoutLocation()

        guard case .failed(let message) = result else {
            return XCTFail("A tunnel that survives quit must be reported, got \(result)")
        }
        XCTAssertTrue(message.contains("tunnel PID 4242 is still running"), message)
    }

    func testPreserveAndQuitKeepsHeldTruthAndManagedHelperAlive() async throws {
        let fake = FakeLocationInjector()
        let helperID = UUID()
        let source = FakeManagedLocationSessionSource(helperID: helperID, sessions: [])
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: source,
            tunnelQuitController: tunnel
        )
        state.stageLocation(first, for: .teleport)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value

        let receipt = try XCTUnwrap(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        let actualChannel = try XCTUnwrap(receipt.actualChannel)
        source.adoptedHelperSessions = [ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash("ack-device"),
            requestID: receipt.requestID.uuidString,
            sessionGeneration: receipt.sessionGeneration,
            physicalTransport: receipt.transport.rawValue,
            actualChannel: actualChannel.rawValue,
            endpointClass: receipt.endpointClass.rawValue,
            coordinate: ManagedLocationHelperCoordinate(
                latitude: receipt.coordinate.latitude,
                longitude: receipt.coordinate.longitude
            ),
            acknowledgedAt: receipt.completedAt.timeIntervalSince1970
        )]

        let result = await state.prepareForQuit(.preserveAndQuit)

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.startCallCount, 1)
        XCTAssertEqual(source.refreshCallCount, 1)
        XCTAssertEqual(source.shutdownCallCount, 0)
        // The helper injects only over the app tunnel's RSD endpoint (885ea3a), so a
        // preserved location needs the tunnel kept alive deliberately, not stopped.
        XCTAssertEqual(tunnel.stopCallCount, 0)
        XCTAssertEqual(tunnel.retainCallCount, 1)
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, receipt)
        let preserveCalls = await fake.calls()
        XCTAssertFalse(preserveCalls.contains { call in
            if case .clear = call { return true }
            return false
        })
    }

    func testTransportReplacementDuringAConfirmedClearReportsClearAndTheLiveConnectionReady() async throws {
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: source
        )
        state.stageLocation(first, for: .teleport)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        let receipt = try XCTUnwrap(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)

        await fake.setShouldBlockClear(true)
        let clearing = Task { await state.clearLocation() }
        try await fake.waitForClearEntered()
        let wifiDevice = Device(
            id: session.stableDeviceID,
            displayName: "Ack Device",
            connectionType: .wifi
        )
        state.selectDevice(wifiDevice)
        await drainSelectionCallbacks()

        guard case .failed(let reason) = state.locationSessionCoordinator.state.connection else {
            await fake.releaseClear()
            await clearing.value
            return XCTFail("Expected transport replacement to fail connection during Clear")
        }
        XCTAssertTrue(reason.contains("transport changed"))
        // The Clear owns the location dimension until it returns; the replacement fails
        // only the connection (a phase moved off `.clearing` wedged Clear, live 2026-11-01).
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .clearing)
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt, receipt)

        await fake.releaseClear()
        await clearing.value
        // The injector confirmed the Clear: the device holds nothing, so the location
        // dimension is idle and Clear is reported as done. The Clear itself does not
        // repair the connection; the helper's probe on the transport the device is now
        // selected on does: the replaced (Wi-Fi) connection is live, so it is Ready on
        // the next generation (three-dimensional state truth).
        XCTAssertEqual(state.locationSessionCoordinator.state.application, .idle)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        // PRODUCT_REQUIREMENTS 5.2: the cleared point stays staged (not applied).
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, receipt.coordinate)
        XCTAssertNil(state.locationPresentation.appliedCoordinate)
        guard case .ready(let replaced) = state.locationSessionCoordinator.state.connection else {
            return XCTFail("A live replaced connection is Ready again, got \(state.locationSessionCoordinator.state.connection)")
        }
        XCTAssertEqual(replaced.transport, .wifi)
        XCTAssertGreaterThan(replaced.generation, session.generation)
        XCTAssertNil(state.moveBlockedByClear)
        XCTAssertEqual(state.statusMessage, "Location cleared. The last spot is staged for the next mode.")
        XCTAssertFalse(state.requiresLocationQuitDecision)
    }

    func testClearAndQuitRequiresClearThenShutsDownManagedHelper() async throws {
        let fake = FakeLocationInjector()
        let source = FakeManagedLocationSessionSource(helperID: UUID(), sessions: [])
        let tunnel = FakeTunnelQuitController()
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: source,
            tunnelQuitController: tunnel
        )
        state.stageLocation(first, for: .teleport)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value

        let result = await state.prepareForQuit(.clearAndQuit)

        XCTAssertEqual(result, .terminate)
        XCTAssertEqual(source.shutdownCallCount, 1)
        XCTAssertEqual(tunnel.stopCallCount, 1)
        XCTAssertEqual(tunnel.retainCallCount, 0)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        let clearCalls = await fake.calls()
        XCTAssertTrue(clearCalls.contains { call in
            if case .clear = call { return true }
            return false
        })
    }

    func testTeleportDoesNotBecomeActiveBeforeAcknowledgement() async {
        let fake = FakeLocationInjector()
        let (state, session) = makeAcknowledgementState(injector: fake, mode: .teleport)
        state.stageLocation(first, for: .teleport)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()

        XCTAssertFalse(state.isSimulating)
        XCTAssertNil(state.currentLocation)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, first)

        await fake.releaseNextApplication(session: session)
        await application.value

        XCTAssertTrue(state.isSimulating)
        XCTAssertEqual(state.currentLocation, first)
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate, first)
    }

    func testJumpAdvancesExactlyOneHopAfterAcknowledgement() async {
        let fake = FakeLocationInjector()
        let (state, session) = makeAcknowledgementState(injector: fake, mode: .jump)
        state.stageLocation(first, for: .jump)
        state.stageLocation(second, for: .jump)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()

        XCTAssertEqual(state.jumpIndex, 0)
        XCTAssertNil(state.currentLocation)
        XCTAssertFalse(state.isSimulating)

        await fake.releaseNextApplication(session: session)
        await application.value

        XCTAssertEqual(state.jumpIndex, 1)
        XCTAssertEqual(state.currentLocation, first)
        XCTAssertTrue(state.isSimulating)
        let calls = await fake.calls()
        XCTAssertEqual(calls.filter { if case .apply = $0 { return true }; return false }.count, 1)
    }

    func testQueuedJumpDoesNotAdvanceProgressOrClaimActiveLocation() async {
        let fake = FakeLocationInjector()
        let (state, session) = makeAcknowledgementState(injector: fake, mode: .jump)
        state.stageLocation(first, for: .jump)

        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session, outcome: .queued)
        await application.value

        XCTAssertEqual(state.jumpIndex, 0)
        XCTAssertNil(state.currentLocation)
        XCTAssertFalse(state.isSimulating)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, first)
        XCTAssertNil(state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertNotNil(state.statusMessage)
    }

    // MARK: - Reapply location and Reconnect tunnel (owner decision 2026-11-03)

    private func applyCount(_ fake: FakeLocationInjector) async -> Int {
        await fake.calls().filter { if case .apply = $0 { return true }; return false }.count
    }

    private func tunnel(_ state: TunnelState) -> FakeReconnectTunnel {
        let tunnel = FakeReconnectTunnel()
        tunnel.state = state
        tunnel.reconnectDeviceId = "ack-device"
        return tunnel
    }

    /// Applies once through the Move path, then forces a connection-class rejection so the
    /// coordinator classifies the connection as failed while the location is held.
    private func makeHeldStateWithFailedConnection(
        _ fake: FakeLocationInjector,
        tunnel: FakeReconnectTunnel,
        deviceManager: DeviceManager? = nil
    ) async throws -> (AppState, LocationSessionIdentity) {
        let (state, session) = makeAcknowledgementState(
            injector: fake,
            mode: .teleport,
            managedSessionSource: FakeManagedLocationSessionSource(helperID: nil, sessions: []),
            deviceManager: deviceManager,
            tunnel: tunnel
        )
        state.stageLocation(first, for: .teleport)
        let application = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await application.value
        XCTAssertEqual(state.currentLocation, first)

        let rejected = try state.locationSessionCoordinator.beginApplication()
        state.locationSessionCoordinator.reject(requestID: rejected.id, error: LocationInjectionError.endpointUnreachable)
        guard case .failed = state.locationSessionCoordinator.state.connection else {
            XCTFail("Expected the connection-class rejection to fail the connection")
            return (state, session)
        }
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, first)
        return (state, session)
    }

    // G5 U2 (D2): Stop and Retry Disconnect match a held session's hash against every device
    // AppState knows: listed, selected and pairing-record devices, each once, in that order.
    func testTunnelCandidateDeviceIDsAreTheListedSelectedAndPairingRecordDevicesOnce() {
        XCTAssertEqual(
            AppState.tunnelCandidateDeviceIDs(listed: ["A", "B"], selected: "C", pairingRecords: ["B", "D", "C"]),
            ["A", "B", "C", "D"]
        )
        XCTAssertEqual(AppState.tunnelCandidateDeviceIDs(listed: [], selected: nil, pairingRecords: []), [])
    }

    func testTheTunnelMatchesHeldSessionsAgainstTheDevicesAppStateKnows() {
        let state = AppState(startBackgroundServices: false, wireSharedServiceCallbacks: true, locationInjector: ScriptedLocationInjector())
        addTeardownBlock { @MainActor in TunneldManager.shared.candidateDeviceIDs = { [] } }
        let listed = Device(id: "00008130-0011223344556677", displayName: "Listed", connectionType: .wifi)
        let paired = Device(id: "00000000-0000000000000007", displayName: "Paired iOS Device", connectionType: .wifi)
        state.device.availableDevices = [listed]
        state.device.selectedDevice = listed
        state.device.deviceManager.recordKnownPairingRecordDevicesForTesting([paired])

        XCTAssertEqual(TunneldManager.shared.candidateDeviceIDs(), [listed.id, paired.id])
    }

    private func assertTunnelUntouched(_ tunnel: FakeReconnectTunnel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(tunnel.reconnectCalls, [], "no tunnel reconnect", file: file, line: line)
        XCTAssertEqual(tunnel.automaticStarts, [], "no tunnel start", file: file, line: line)
        XCTAssertEqual(tunnel.stopCalls, 0, "no tunnel stop", file: file, line: line)
        XCTAssertFalse(tunnel.isStoppedByUser, "no tunnel latch change", file: file, line: line)
    }

    /// The location area's Reapply location sends the held location again over the live
    /// connection through the normal receipt path; it never starts, restarts or stops the
    /// tunnel (the tunnel pill owns the tunnel).
    func testReapplyLocationReappliesTheHeldLocationAndNeverTouchesTheTunnel() async throws {
        let fake = FakeLocationInjector()
        let live = tunnel(.running)
        let (state, session) = try await makeHeldStateWithFailedConnection(fake, tunnel: live)
        XCTAssertEqual(state.locationReapplyAvailability, .available)

        let reapply = Task { await state.reapplyLocation() }
        let reconnected = try await awaitReadyIdentity(in: state)
        await fake.waitUntilApplicationPending()
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive, "active only once acknowledged")
        await fake.releaseNextApplication(session: reconnected)
        await reapply.value

        guard case .ready(let restored) = state.locationSessionCoordinator.state.connection else {
            return XCTFail("Expected Reapply to restore a ready location session")
        }
        XCTAssertEqual(restored.stableDeviceID, session.stableDeviceID)
        XCTAssertEqual(restored.generation, session.generation + 1)
        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        XCTAssertEqual(state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate, first)
        XCTAssertEqual(state.currentLocation, first)
        let applies = await applyCount(fake)
        XCTAssertEqual(applies, 2)
        assertTunnelUntouched(live)
    }

    func testReapplyLocationIsDisabledWhileTheTunnelIsNotLive() async throws {
        for notLive: TunnelState in [.idle, .error("Health check failed"), .starting, .stopping] {
            let fake = FakeLocationInjector()
            let down = tunnel(notLive)
            let (state, _) = try await makeHeldStateWithFailedConnection(fake, tunnel: down)
            XCTAssertEqual(state.locationReapplyAvailability,
                           .unavailable(reason: "Connect first: the tunnel is not live"), "\(notLive)")

            await state.reapplyLocation()

            let applies = await applyCount(fake)
            XCTAssertEqual(applies, 1, "nothing is sent (\(notLive))")
            XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
            assertTunnelUntouched(down)
        }
    }

    func testReapplyLocationWithNothingHeldIsDisabledAndSendsNothing() async {
        let fake = FakeLocationInjector()
        let live = tunnel(.running)
        let (state, _) = makeAcknowledgementState(injector: fake, mode: .teleport, tunnel: live)
        // Selected but never sent: nothing is held (PRODUCT_REQUIREMENTS 5.2).
        state.locationSessionCoordinator.select(first, mode: .teleport)
        XCTAssertEqual(state.locationReapplyAvailability,
                       .unavailable(reason: "Nothing to reapply: no location is held"))

        await state.reapplyLocation()

        let calls = await fake.calls()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        assertTunnelUntouched(live)
    }

    func testReapplyLocationTappedTwiceReappliesOnce() async throws {
        let fake = FakeLocationInjector()
        let live = tunnel(.running)
        let (state, _) = try await makeHeldStateWithFailedConnection(fake, tunnel: live)

        let firstTap = Task { await state.reapplyLocation() }
        let secondTap = Task { await state.reapplyLocation() }
        let reconnected = try await awaitReadyIdentity(in: state)
        await fake.waitUntilApplicationPending()
        XCTAssertEqual(state.locationReapplyAvailability, .unavailable(reason: "Reapplying the location…"))
        await fake.releaseNextApplication(session: reconnected)
        await firstTap.value
        await secondTap.value

        XCTAssertTrue(state.locationSessionCoordinator.state.application.isActive)
        let applies = await applyCount(fake)
        XCTAssertEqual(applies, 2)
        assertTunnelUntouched(live)
    }

    /// The tunnel pill's Reconnect tunnel reopens the tunnel (the no-stop path) and never
    /// sends the location itself; reapplying is the location area's Reapply location.
    func testReconnectTunnelReopensTheTunnelAndNeverReappliesTheLocation() async throws {
        let fake = FakeLocationInjector()
        let deviceManager = ReconnectStubDeviceManager(startBackgroundServices: false)
        let failed = tunnel(.error("Health check failed"))
        let (state, _) = try await makeHeldStateWithFailedConnection(fake, tunnel: failed, deviceManager: deviceManager)

        await state.reconnectTunnel()
        failed.state = .running
        for _ in 0..<50 { await Task.yield() }

        XCTAssertEqual(failed.reconnectCalls.count, 1, "Reconnect goes through the no-stop path")
        XCTAssertEqual(failed.stopCalls, 0, "it never stops the tunnel")
        let applies = await applyCount(fake)
        XCTAssertEqual(applies, 1, "the location is not reapplied by Reconnect tunnel")
        XCTAssertFalse(state.locationSessionCoordinator.state.application.isActive)
        guard case .failed = state.locationSessionCoordinator.state.connection else {
            return XCTFail("the location session is left to Reapply location")
        }
        XCTAssertEqual(state.locationReapplyAvailability, .available, "now the location area can reapply")
    }

    // MARK: Prepare for Wi-Fi asks before it touches the phone (owner decision 2026-11-06)

    private final class WiFiPreparationRecorder {
        var calls: [String] = []
        var pairError: Error?

        func operations(for device: Device) -> WiFiPreparation.Operations {
            WiFiPreparation.Operations(
                pair: { [self] in
                    calls.append("pair \(device.id)")
                    if let pairError { throw pairError }
                },
                switchToWiFi: { [self] in calls.append("switch to Wi-Fi") },
                refresh: { [self] in calls.append("refresh") }
            )
        }
    }

    /// A USB-preferred phone on the cable; the Preferred Connection is the connection mode.
    private func wifiPreparationState(
        holdsLocation: Bool,
        recorder: WiFiPreparationRecorder,
        preferred: DeviceManager.ConnectionMode = .usb
    ) -> AppState {
        let source = FakeManagedLocationSessionSource(helperID: nil, sessions: [])
        source.hasRecordedHeldSessions = holdsLocation
        let state = AppState(startBackgroundServices: false, managedLocationSessionSource: source)
        state.deviceManager.connectionMode = preferred
        state.wifiPreparationOperations = { recorder.operations(for: $0) }
        state.selectDevice(Device(
            id: "00008130-0011223344556677", displayName: "Test Device", connectionType: .usb,
            productType: "iPhone17,1", productVersion: "27.0"
        ))
        return state
    }

    func testWithALocationHeldPrepareForWiFiRunsNothingBeforeTheUserConfirms() async {
        let recorder = WiFiPreparationRecorder()
        let state = wifiPreparationState(holdsLocation: true, recorder: recorder)
        let statusBefore = state.statusMessage

        let confirmation = await state.prepareSelectedDeviceForWiFi()

        XCTAssertNotNil(confirmation, "the dialog is shown first")
        XCTAssertEqual(recorder.calls, [], "no pairing, no switch, no refresh before the answer")
        XCTAssertEqual(state.statusMessage, statusBefore)
    }

    func testCancelLeavesThePhoneThePreferenceAndTheConnectionUntouched() async throws {
        let recorder = WiFiPreparationRecorder()
        let state = wifiPreparationState(holdsLocation: true, recorder: recorder)
        let modeBefore = state.deviceManager.connectionMode
        var pending = await state.prepareSelectedDeviceForWiFi()
        let confirmation = try XCTUnwrap(pending)

        WiFiPreparation.respond(.cancel, to: confirmation, pending: &pending) { _ in
            XCTFail("Cancel runs nothing")
        }

        XCTAssertNil(pending, "the dialog closes")
        XCTAssertEqual(recorder.calls, [])
        XCTAssertEqual(state.deviceManager.connectionMode, modeBefore)
    }

    func testSwitchNowPairsFirstAndThenSwitches() async throws {
        let recorder = WiFiPreparationRecorder()
        let state = wifiPreparationState(holdsLocation: true, recorder: recorder)
        let requested = await state.prepareSelectedDeviceForWiFi()
        let confirmation = try XCTUnwrap(requested)
        XCTAssertTrue(confirmation.switchesToWiFi, "USB is preferred, so Switch Now also switches")

        await state.confirmWiFiPreparation(confirmation)

        XCTAssertEqual(recorder.calls, ["pair 00008130-0011223344556677", "switch to Wi-Fi", "refresh"])
        XCTAssertEqual(state.statusMessage, WiFiPreparation.status(for: .prepared(switchedToWiFi: true)))
    }

    func testWithoutAHeldLocationPrepareForWiFiRunsAtOnce() async {
        let recorder = WiFiPreparationRecorder()
        let state = wifiPreparationState(holdsLocation: false, recorder: recorder)

        let confirmation = await state.prepareSelectedDeviceForWiFi()

        XCTAssertNil(confirmation)
        XCTAssertEqual(recorder.calls.first, "pair 00008130-0011223344556677")
        XCTAssertEqual(recorder.calls.last, "refresh")
    }

    /// Already Wi-Fi preferred: the pairing still talks to the phone over the cable, so a
    /// held location still asks first, and nothing switches.
    func testWithWiFiPreferredAHeldLocationStillAsksAndNothingSwitches() async throws {
        let recorder = WiFiPreparationRecorder()
        let state = wifiPreparationState(holdsLocation: true, recorder: recorder, preferred: .wifi)
        let requested = await state.prepareSelectedDeviceForWiFi()
        let confirmation = try XCTUnwrap(requested)
        XCTAssertFalse(confirmation.switchesToWiFi)
        XCTAssertEqual(recorder.calls, [])

        await state.confirmWiFiPreparation(confirmation)

        XCTAssertEqual(recorder.calls, ["pair 00008130-0011223344556677", "refresh"])
        XCTAssertEqual(state.statusMessage, WiFiPreparation.status(for: .prepared(switchedToWiFi: false)))
    }

    func testAFailedPairingNeitherSwitchesNorClaimsWiFi() async throws {
        struct PairingFailed: LocalizedError { var errorDescription: String? { "the iPhone refused pairing" } }
        let recorder = WiFiPreparationRecorder()
        recorder.pairError = PairingFailed()
        let state = wifiPreparationState(holdsLocation: true, recorder: recorder)
        let requested = await state.prepareSelectedDeviceForWiFi()
        let confirmation = try XCTUnwrap(requested)

        await state.confirmWiFiPreparation(confirmation)

        XCTAssertEqual(recorder.calls, ["pair 00008130-0011223344556677"], "no switch and no refresh after a failure")
        XCTAssertEqual(state.statusMessage, "Wi\u{2011}Fi preparation failed: the iPhone refused pairing")
    }
}
