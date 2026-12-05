//
//  AutomaticReconnectTests.swift
//  PathChangerTests
//
//  PRODUCT_REQUIREMENTS §7.3 automatic reconnect (owner decision 2026-11-02): after a
//  connection loss the user did not cause, PathChanger waits for the phone, reopens the
//  helper's unprivileged connection and reapplies the held coordinate without Start.
//  Overnight 2026-11-01 one 5-attempt burst ended "recoveryExhausted" and nothing retried.
//
//  No device, no tunnel, no privilege: the injector, device manager, tunnel controller,
//  sleeper and clock are fakes. Every wait is bounded so a regression fails, not hangs.
//

import XCTest
import Combine
@testable import PathChanger

// MARK: - Test doubles

/// Records each requested delay and holds it until the test releases it (or the waiting
/// task is cancelled), so the reconnect schedule is observable without real time.
actor ControlledReconnectSleeper: RecoverySleeping {
    private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var order: [Int] = []
    private var nextID = 0
    private var requests: [TimeInterval] = []
    private var cancellations = 0

    func sleep(seconds: TimeInterval) async throws {
        let id = nextID
        nextID += 1
        requests.append(seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters[id] = continuation
                order.append(id)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        cancellations += 1
        continuation.resume(throwing: CancellationError())
    }

    func releaseOldest() {
        guard let id = order.first, let continuation = waiters.removeValue(forKey: id) else { return }
        order.removeFirst()
        continuation.resume()
    }

    func recordedRequests() -> [TimeInterval] { requests }
    func pendingCount() -> Int { waiters.count }
    func cancellationCount() -> Int { cancellations }
}

@MainActor
final class ReconnectTestClock {
    var now = Date(timeIntervalSinceReferenceDate: 7_000_000)
}

@MainActor
final class ReconnectTestFlag {
    var value = false
}

/// Holds a caller until `open()`.
actor ReconnectTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private final class QuietReconnectDeviceManager: DeviceManager {
    private(set) var refreshCount = 0
    override func refreshDevices() async { refreshCount += 1 }
}

private final class EmptyManagedSessionSource: ManagedLocationSessionSource {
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

/// Like the bridge after it replaced a foreign helper: hands out the held session that
/// helper listed, once, stamped `.initial` (an earlier launch recorded it).
private final class InheritingManagedSessionSource: ManagedLocationSessionSource {
    var inherited: ManagedLocationInheritedSession?
    /// False: behaves like a bridge that never heard of a Clear (only the stamp is left).
    var honoursDiscard = true
    private(set) var discardCount = 0
    var onReplacedHelperLocationEnded: (@MainActor (String) -> Void)?
    var adoptedHelperID: UUID? { nil }
    var adoptedHelperSessions: [ManagedLocationHelperSession] { [] }
    var hasRecordedHeldSessions: Bool { false }
    var isHelperRunning: Bool { true }
    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        .connected
    }
    func start() async throws {}
    func refreshAdoptedHelperSessions() async throws {}
    func shutdownHelper() async throws {}
    func clearLocationOverDeviceConnection(_ deviceId: String, transport: LocationTransport, sessionGeneration: UInt64?) async throws {}
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool { true }
    func takeInheritedHeldSession(for deviceID: String) -> ManagedLocationInheritedSession? {
        guard let inherited, inherited.session.matches(deviceID: deviceID) else { return nil }
        self.inherited = nil
        return inherited
    }
    func inheritedHeldSession(for deviceID: String) -> ManagedLocationInheritedSession? {
        guard let inherited, inherited.session.matches(deviceID: deviceID) else { return nil }
        return inherited
    }
    func discardInheritedHeldSessions() {
        discardCount += 1
        if honoursDiscard { inherited = nil }
    }
    /// The bridge replacing a foreign helper: its sessions are stamped `.initial`, since an
    /// earlier launch recorded them (review 2026-11-03 round 2 issue 1).
    func inherit(_ session: ManagedLocationHelperSession, helperID: UUID = UUID()) {
        inherited = ManagedLocationInheritedSession(helperID: helperID, session: session,
                                                    clearEpoch: 0, supersedeGeneration: 0)
    }
    /// A replacement whose await spans a user action ends the same way.
    func finishReplacement(_ session: ManagedLocationHelperSession, helperID: UUID = UUID()) {
        inherit(session, helperID: helperID)
    }
}

private final class RecordingTunnelQuitController: TunnelQuitControlling {
    private(set) var resumedDevices: [String] = []
    func stopTunnelForQuit() async -> TunnelQuitStopResult { .stopped }
    func retainTunnelForPreservedLocation() {}
    func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>? { nil }
    func resumeLocationCommands(for deviceId: String) { resumedDevices.append(deviceId) }
}

/// A helper record holding a session for the awaited phone; counts the liveness probes
/// the record restore runs (it probes only once it decided it may restore).
private final class ProbeCountingManagedSessionSource: ManagedLocationSessionSource {
    let adoptedHelperID: UUID? = UUID()
    let adoptedHelperSessions: [ManagedLocationHelperSession]
    var hasRecordedHeldSessions: Bool { true }
    var isHelperRunning: Bool { true }
    private(set) var probeCount = 0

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
        probeCount += 1
        return .notConnected("test")
    }
    func start() async throws {}
    func refreshAdoptedHelperSessions() async throws {}
    func shutdownHelper() async throws {}
    func clearLocationOverDeviceConnection(_ deviceId: String, transport: LocationTransport, sessionGeneration: UInt64?) async throws {}
    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool { true }
}

/// Records each Developer Disk Image command and when it ran relative to the applies.
actor DDICommandRecorder {
    private(set) var commands: [[String]] = []
    private(set) var appliesSeenAtEachCommand: [Int] = []

    func record(_ command: [String], appliesSoFar: Int) {
        commands.append(command)
        appliesSeenAtEachCommand.append(appliesSoFar)
    }
}

private struct DDIRunnerFailure: Error {}

private struct BoundedWaitTimeout: Error {}

// MARK: - Pure policy and schedule

@MainActor
final class AutomaticReconnectPolicyTests: XCTestCase {
    private let id = "00008130-0011223344556677"
    private let receipt = LocationInjectionReceipt(
        requestID: UUID(), session: UUID(),
        coordinate: LocationCoordinate(latitude: 35.6762, longitude: 139.6503),
        completedAt: Date(timeIntervalSince1970: 1_789_000_000), outcome: .applied
    )

    private func inputs(
        enabled: Bool = true, latched: Bool = false, clearPending: Bool = false,
        application: LocationApplicationPhase? = nil, receipt hasReceipt: Bool = true,
        awaited: String?? = .none, selected: String? = nil
    ) -> AutoReconnectPolicy.Inputs {
        AutoReconnectPolicy.Inputs(
            isEnabled: enabled,
            isLatchedByUser: latched,
            hasClearPending: clearPending,
            application: application ?? .uncertain(lastReceipt: receipt, reason: "lost"),
            hasAcknowledgedReceipt: hasReceipt,
            awaitedDeviceID: awaited ?? id,
            selectedDeviceID: selected
        )
    }

    func testAHeldLocationLostWithoutTheUserWaitsForItsDevice() {
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs()), .wait(deviceID: id))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .lost("gone"))), .wait(deviceID: id))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(selected: id)), .wait(deviceID: id))
    }

    func testEveryRefusalHasItsReason() {
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(enabled: false)), .refuse(.disabled))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(latched: true)), .refuse(.stoppedByUser))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(clearPending: true)), .refuse(.clearPending))
        // After a successful Clear the last point is only staged: desired, no receipt, idle.
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .idle, receipt: false)), .refuse(.nothingHeld))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .idle)), .refuse(.nothingHeld))
        XCTAssertEqual(
            AutoReconnectPolicy.evaluate(inputs(application: .uncertain(lastReceipt: nil, reason: "x"), receipt: false)),
            .refuse(.nothingHeld)
        )
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .active(receipt: receipt))), .refuse(.nothingHeld))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .clearing)), .refuse(.nothingHeld))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(application: .failed("x"))), .refuse(.nothingHeld))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(awaited: .some(nil))), .refuse(.noDevice))
        XCTAssertEqual(AutoReconnectPolicy.evaluate(inputs(selected: "00000000-0000000000000009")),
                       .refuse(.otherDeviceSelected))
    }

    func testBurstsAreSpacedAndBackOffToFiveMinutes() {
        XCTAssertEqual((0...6).map(AutoReconnectSchedule.spacing(afterFailedBursts:)), [0, 20, 40, 80, 160, 300, 300])
        XCTAssertEqual((0...5).map(AutoReconnectSchedule.fallbackDelay(afterFailedBursts:)), [60, 60, 120, 240, 300, 300])
        for failures in 0...20 {
            XCTAssertGreaterThanOrEqual(
                AutoReconnectSchedule.fallbackDelay(afterFailedBursts: failures),
                AutoReconnectSchedule.spacing(afterFailedBursts: failures)
            )
        }
    }
}

// MARK: - AppState

/// Finding 12: a second wait must end a first one still stored, not leak it.
@MainActor
final class AutoReconnectWaiterTests: XCTestCase {
    @MainActor
    private final class WakeBox {
        var value: AutoReconnectWaiter.Wake?
    }

    func testASecondWaitEndsTheFirstInsteadOfLeakingIt() async throws {
        let waiter = AutoReconnectWaiter()
        let sleeper = ControlledReconnectSleeper()
        let first = WakeBox()
        _ = Task { @MainActor in first.value = await waiter.wait(timeout: 60, sleeper: sleeper) }
        var deadline = Date().addingTimeInterval(2)
        while await sleeper.pendingCount() < 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        let second = Task { @MainActor in await waiter.wait(timeout: 60, sleeper: sleeper) }
        deadline = Date().addingTimeInterval(2)
        while first.value == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        XCTAssertEqual(first.value, .cancelled, "the first wait must end, not hang with a dropped continuation")
        waiter.signalReachable()
        let secondWake = await second.value
        XCTAssertEqual(secondWake, .reachable)
    }

    // Review 2026-11-03 issue 11: an advert wake must not be logged as visibility.

    func testAnAdvertWakesAWaitWithItsOwnReason() async throws {
        let waiter = AutoReconnectWaiter()
        let sleeper = ControlledReconnectSleeper()
        let wait = Task { @MainActor in await waiter.wait(timeout: 60, sleeper: sleeper) }
        let deadline = Date().addingTimeInterval(2)
        while await sleeper.pendingCount() < 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        waiter.signalRemotePairingAdvert()

        let wake = await wait.value
        XCTAssertEqual(wake, .remotePairingAdvert)
    }

    func testAPendingAdvertKeepsItsReasonAndVisibilityOutranksIt() async {
        let waiter = AutoReconnectWaiter()
        let sleeper = ControlledReconnectSleeper()

        waiter.signalRemotePairingAdvert()
        let advertOnly = await waiter.wait(timeout: 60, sleeper: sleeper)
        XCTAssertEqual(advertOnly, .remotePairingAdvert)

        waiter.signalRemotePairingAdvert()
        waiter.signalReachable()
        let advertThenVisible = await waiter.wait(timeout: 60, sleeper: sleeper)
        XCTAssertEqual(advertThenVisible, .reachable)

        waiter.signalReachable()
        waiter.signalRemotePairingAdvert()
        let visibleThenAdvert = await waiter.wait(timeout: 60, sleeper: sleeper)
        XCTAssertEqual(visibleThenAdvert, .reachable, "an advert never downgrades real visibility")
    }

    func testTheWakeLogTextSaysAnAdvertIsNotVisibility() {
        XCTAssertEqual(AutoReconnectWaiter.Wake.reachable.logText, "The phone is visible again")
        XCTAssertEqual(AutoReconnectWaiter.Wake.timeout.logText, "Fallback timer")
        let advert = AutoReconnectWaiter.Wake.remotePairingAdvert.logText
        XCTAssertTrue(advert.contains("RemotePairing advert"), advert)
        XCTAssertFalse(advert.contains("visible again"), advert)
    }

    func testTheTunnelGoingLiveOutranksEveryOtherPendingSignal() async {
        let waiter = AutoReconnectWaiter()
        let sleeper = ControlledReconnectSleeper()

        waiter.signalTunnelLive()
        waiter.signalReachable()
        waiter.signalRemotePairingAdvert()
        let pending = await waiter.wait(timeout: 60, sleeper: sleeper)
        XCTAssertEqual(pending, .tunnelLive)
        XCTAssertEqual(AutoReconnectWaiter.Wake.tunnelLive.logText, "The tunnel is live again")
    }

    /// The spacing between bursts ends early only for the tunnel going live; other signals
    /// stay pending (the next burst starts with them discarded, as before).
    func testAWaitThatEndsOnlyOnTheTunnelKeepsOtherSignalsPending() async throws {
        let waiter = AutoReconnectWaiter()
        let sleeper = ControlledReconnectSleeper()
        let wait = Task { @MainActor in
            await waiter.wait(timeout: 20, sleeper: sleeper, endingOn: [.tunnelLive])
        }
        let deadline = Date().addingTimeInterval(2)
        while await sleeper.pendingCount() < 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        waiter.signalReachable()
        waiter.signalRemotePairingAdvert()
        for _ in 0..<10 { await Task.yield() }
        let pendingSleeps = await sleeper.pendingCount()
        XCTAssertEqual(pendingSleeps, 1, "visibility does not end the spacing")

        waiter.signalTunnelLive()
        let wake = await wait.value
        XCTAssertEqual(wake, .tunnelLive)
        let next = await waiter.wait(timeout: 60, sleeper: sleeper)
        XCTAssertEqual(next, .reachable, "the visibility seen meanwhile is still pending")
    }
}

@MainActor
final class AutomaticReconnectTests: XCTestCase {
    private let deviceID = "00008130-0011223344556677"
    private let held = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private var phone: Device {
        Device(id: deviceID, displayName: "Owner iPhone", connectionType: .wifi,
               productType: "iPhone17,1", productVersion: "27.2", deviceName: "Owner iPhone")
    }
    private let oneAttempt = ReconnectionStrategy(
        maxAttempts: 1, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0
    )

    private struct Fixture {
        let state: AppState
        let injector: FakeLocationInjector
        let sleeper: ControlledReconnectSleeper
        let clock: ReconnectTestClock
        let deviceManager: QuietReconnectDeviceManager
        let tunnel: RecordingTunnelQuitController
    }

    private func makeFixture(
        managedSource: (any ManagedLocationSessionSource)? = nil,
        ddiRunner: (([String]) async throws -> String)? = nil,
        tunnelReconnect: FakeReconnectTunnel? = nil,
        automaticReconnectEnabled: Bool = true
    ) -> Fixture {
        let injector = FakeLocationInjector()
        let deviceManager = QuietReconnectDeviceManager(startBackgroundServices: false)
        deviceManager.connectionMode = .wifi
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let tunnel = RecordingTunnelQuitController()
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            managedLocationSessionSource: managedSource ?? EmptyManagedSessionSource(),
            deviceManager: deviceManager,
            ddiPreparerFactory: ddiRunner.map { runner -> (DeviceManager) -> DeveloperDiskImagePreparer in
                { _ in DeveloperDiskImagePreparer(runner: runner, allowsNetworkFallback: { false }) }
            },
            tunnelQuitController: tunnel,
            automaticReconnect: AutomaticReconnectEnvironment(
                isEnabled: automaticReconnectEnabled,
                sleeper: sleeper,
                now: { clock.now },
                burstStrategy: oneAttempt
            ),
            tunnelAutoReconnect: tunnelReconnect.map { fake in
                TunnelAutoReconnectEnvironment(isEnabled: true, tunnel: fake,
                                               sleeper: ControlledReconnectSleeper(), now: { clock.now })
            }
        )
        state.device.availableDevices = [phone]
        state.device.wifiDirectDeviceIds = [deviceID]
        state.device.selectedDevice = phone
        addTeardownBlock { @MainActor in
            // A burst left mid-apply would wait forever on the fake (it ignores
            // cancellation): release its application while the wait stops.
            let stop = Task { @MainActor in await state.stopAutomaticReconnect(reason: "test teardown") }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let pending = await injector.pendingApplicationCount()
                guard state.isAwaitingAutomaticReconnect || pending > 0 else { break }
                await injector.cancelNextApplication()
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            await stop.value
        }
        return Fixture(state: state, injector: injector, sleeper: sleeper, clock: clock,
                       deviceManager: deviceManager, tunnel: tunnel)
    }

    /// A tunnel that is live: Reapply location sends only over a live connection.
    private func liveTunnel() -> FakeReconnectTunnel {
        let tunnel = FakeReconnectTunnel()
        tunnel.state = .running
        return tunnel
    }

    /// The held location: generation 1 acknowledged over Wi-Fi.
    private func seedHeldLocation(_ fixture: Fixture) throws {
        let coordinator = fixture.state.locationSessionCoordinator
        let session = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                              endpointClass: .direct, generation: 1)
        coordinator.select(held, mode: .teleport)
        coordinator.connectionReady(session)
        let request = try coordinator.beginApplication()
        XCTAssertNil(coordinator.accept(LocationInjectionReceipt.accepted(
            request: request, endpointClass: .direct,
            session: LocationBridgeSession(sessionID: UUID(), generation: 1),
            outcome: .applied, completedAt: Date(timeIntervalSince1970: 1_789_000_000)
        )))
    }

    /// The phone dropped out of every source; discovery deselected it (as it does).
    private func losePhone(_ fixture: Fixture) {
        fixture.state.device.wifiDirectDeviceIds = []
        fixture.state.device.selectedDevice = nil
        fixture.state.device.onLocationSessionLoss?(.selectedDeviceLost(stableDeviceID: deviceID))
    }

    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline {
                XCTFail("Timed out waiting for: \(what)")
                throw BoundedWaitTimeout()
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// Lets queued main-actor work run before asserting that nothing happened.
    private func settle() async {
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func applyCount(_ injector: FakeLocationInjector) async -> Int {
        await injector.calls().filter { if case .apply = $0 { return true }; return false }.count
    }

    private func readyIdentity(_ state: AppState) async throws -> LocationSessionIdentity {
        var identity: LocationSessionIdentity?
        try await waitUntil("a ready recovery session") {
            if case .ready(let ready) = state.locationSessionCoordinator.state.connection { identity = ready }
            return identity != nil
        }
        return identity!
    }

    // MARK: Waiting and the phone's return

    func testABurstThatExhaustsKeepsWaitingAndSaysSoInWords() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")

        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in
            throw DeviceError.connectionFailed("No verified transport is available")
        }

        try await waitUntil("waiting for the phone") { fixture.state.isAwaitingAutomaticReconnect }
        XCTAssertNotEqual(fixture.state.lastError, "recoveryExhausted")
        XCTAssertEqual(fixture.state.device.awaitedReconnectDeviceID, deviceID)
        let notice = try XCTUnwrap(fixture.state.automaticReconnectNotice)
        XCTAssertTrue(notice.contains("reconnects"), notice)
        guard case .failed = fixture.state.locationSessionCoordinator.state.connection else {
            return XCTFail("The connection stays Lost while waiting")
        }
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, held)
        XCTAssertFalse(fixture.state.locationSessionCoordinator.state.application.isActive)
    }

    func testThePhoneComingBackRunsOneBurstAndReappliesBeforeActive() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)

        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertEqual(fixture.state.device.awaitedReconnectDeviceID, deviceID)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        let observed300 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed300, [60])
        let observed301 = await applyCount(fixture.injector)
        XCTAssertEqual(observed301, 0)

        fixture.state.device.wifiDirectDeviceIds = [deviceID]

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertFalse(fixture.state.locationSessionCoordinator.state.application.isActive,
                       "Reconnected is not active until the reapply is acknowledged")
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertNotNil(fixture.state.automaticReconnectNotice)
        let identity = try await readyIdentity(fixture.state)
        XCTAssertEqual(identity.generation, 2)
        XCTAssertEqual(identity.transport, .wifi)
        await fixture.injector.releaseNextApplication(session: identity)

        try await waitUntil("reconnected") { !fixture.state.isAwaitingAutomaticReconnect }
        let coordinatorState = fixture.state.locationSessionCoordinator.state
        XCTAssertTrue(coordinatorState.application.isActive)
        XCTAssertEqual(coordinatorState.lastAcknowledgedReceipt?.sessionGeneration, 2)
        XCTAssertEqual(coordinatorState.lastAcknowledgedReceipt?.coordinate, held)
        XCTAssertNil(fixture.state.device.awaitedReconnectDeviceID)
        XCTAssertNil(fixture.state.automaticReconnectNotice)
        XCTAssertEqual(fixture.state.selectedDevice?.id, deviceID)
        XCTAssertEqual(fixture.state.selectedDevice?.displayName, "Owner iPhone")
        await settle()
        let observed325 = await applyCount(fixture.injector)
        XCTAssertEqual(observed325, 1, "exactly one reapply")
        let observed326 = await fixture.sleeper.pendingCount()
        XCTAssertEqual(observed326, 0, "the fallback timer was cancelled")
        XCTAssertTrue(fixture.tunnel.resumedDevices.isEmpty, "auto reconnect never lifts a Stop's block")
    }

    // MARK: The tunnel coming back (live 2026-11-03)

    /// Live 2026-11-03 04:00: the tunnel was live again at 04:00:30, but the held location
    /// was reapplied only at 04:00:42, when the 20 s spacing after an exhausted burst ran
    /// out. The tunnel becoming live is the strongest sign the phone is back: the wait
    /// runs its burst at once, also during the spacing.
    func testTheTunnelComingBackReappliesAtOnceInsteadOfAfterTheSpacing() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("burst 1") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        try await waitUntil("the next wait") { await fixture.sleeper.recordedRequests().count == 2 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the spacing wait") { await fixture.sleeper.recordedRequests() == [60, 60, 20] }

        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("the reapply at once") { await fixture.injector.pendingApplicationCount() == 1 }
        let identity = try await readyIdentity(fixture.state)
        await fixture.injector.releaseNextApplication(session: identity)
        try await waitUntil("reconnected") { !fixture.state.isAwaitingAutomaticReconnect }
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)
        let requests = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(requests, [60, 60, 20], "no further wait: the spacing ended when the tunnel came back")
    }

    /// P0-3: a burst that ends because the old connection could not be confirmed closed
    /// (P0-2) stops the automatic wait: nothing may open a replacement on its own next to
    /// a connection that may still hold the location. The user is told what happened.
    func testAnUnconfirmedTransportCloseStopsTheAutomaticWait() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("burst 1") { await fixture.injector.pendingApplicationCount() == 1 }
        let waitsBefore = await fixture.sleeper.recordedRequests().count
        await fixture.injector.failNextApplication(
            with: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))
        try await waitUntil("the wait stopped") { !fixture.state.isAwaitingAutomaticReconnect }
        await settle()

        let waitsAfter = await fixture.sleeper.recordedRequests().count
        XCTAssertEqual(waitsAfter, waitsBefore, "no further automatic wait")
        let pending = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0)
        XCTAssertFalse(fixture.state.locationSessionCoordinator.state.application.isActive)
        XCTAssertNotNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertEqual(fixture.state.lastError, AppState.transportCloseUnconfirmedText)
    }

    // MARK: P0-4 automatic-recovery budget (owner, 2026-11-29)

    /// One automatic burst that fails: the tunnel edge wakes the wait (and its spacing),
    /// the burst's application fails, and the loop starts its next wait or ends.
    private func failOneAutomaticBurst(_ fixture: Fixture) async throws {
        if await fixture.injector.pendingApplicationCount() == 0 {
            fixture.state.device.onTunnelActiveChanged?(true)
        }
        try await waitUntil("a burst") { await fixture.injector.pendingApplicationCount() == 1 }
        let waits = await fixture.sleeper.recordedRequests().count
        let applies = await applyCount(fixture.injector)
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        // Ended: the loop waits again, stopped, or (a tunnel edge still pending) already
        // started the next burst.
        try await waitUntil("the burst ended") {
            let now = await fixture.sleeper.recordedRequests().count
            let sent = await applyCount(fixture.injector)
            return now > waits || sent > applies || !fixture.state.isAwaitingAutomaticReconnect
        }
    }

    /// Exhaustion is truthful: the last receipt kept, Uncertain (never ended, never
    /// Ready), Clear usable, and the user told to Reapply, Clear or Start.
    private func assertTruthfulExhaustion(
        _ fixture: Fixture, receiptID: UUID?, limit: AutoReconnectBudget.Limit,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let state = fixture.state
        let session = state.locationSessionCoordinator.state
        XCTAssertEqual(state.automaticReconnectExhaustion, limit, file: file, line: line)
        XCTAssertFalse(state.isAwaitingAutomaticReconnect, file: file, line: line)
        XCTAssertNotNil(receiptID, file: file, line: line)
        XCTAssertEqual(session.lastAcknowledgedReceipt?.requestID, receiptID, "the last receipt is kept", file: file, line: line)
        guard case .uncertain = session.application else {
            return XCTFail("expected Uncertain, got \(session.application)", file: file, line: line)
        }
        if case .ready = session.connection { XCTFail("never Ready", file: file, line: line) }
        let presentation = state.locationPresentation
        XCTAssertEqual(presentation.applicationLabel, "Uncertain", file: file, line: line)
        XCTAssertFalse(presentation.isSpoofing, file: file, line: line)
        XCTAssertFalse(presentation.connectionLabel.hasPrefix("Ready"), presentation.connectionLabel, file: file, line: line)
        XCTAssertTrue(presentation.canClear, "Clear ends it", file: file, line: line)
        let text = AppState.automaticReconnectExhaustedText(limit)
        XCTAssertEqual(state.automaticReconnectNotice, text, file: file, line: line)
        XCTAssertEqual(state.lastError, text, file: file, line: line)
    }

    /// Loses the phone and runs `bursts` failing automatic bursts.
    private func exhaustByBursts(_ fixture: Fixture) async throws -> UUID? {
        try seedHeldLocation(fixture)
        let receiptID = fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.requestID
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        for burst in 1...AutoReconnectBudget.maxBursts {
            XCTAssertNil(fixture.state.automaticReconnectExhaustion, "not exhausted before burst \(burst)")
            try await failOneAutomaticBurst(fixture)
        }
        try await waitUntil("the wait stopped") { !fixture.state.isAwaitingAutomaticReconnect }
        return receiptID
    }

    func testAutomaticRecoveryStopsAfterTenBurstsAndSaysTheLocationIsUncertain() async throws {
        let fixture = makeFixture()
        let receiptID = try await exhaustByBursts(fixture)

        assertTruthfulExhaustion(fixture, receiptID: receiptID, limit: .bursts)
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, AutoReconnectBudget.maxBursts)
        // Nothing more is tried on its own: not on a tunnel edge, not on a loss event.
        fixture.state.device.onTunnelActiveChanged?(true)
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        await settle()
        let after = await applyCount(fixture.injector)
        XCTAssertEqual(after, applies)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        assertTruthfulExhaustion(fixture, receiptID: receiptID, limit: .bursts)
    }

    func testAutomaticRecoveryStopsAfterThirtyMinutesWithoutAnotherWake() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        let receiptID = fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.requestID
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await failOneAutomaticBurst(fixture)
        fixture.clock.now = fixture.clock.now.addingTimeInterval(AutoReconnectBudget.maxDuration - 5)
        try await failOneAutomaticBurst(fixture)

        let requests = await fixture.sleeper.recordedRequests()
        let last = try XCTUnwrap(requests.last)
        XCTAssertLessThanOrEqual(last, 5.001, "no wait outlasts the 30-minute budget: \(requests)")
        XCTAssertNil(fixture.state.automaticReconnectExhaustion)
        fixture.clock.now = fixture.clock.now.addingTimeInterval(5)
        await fixture.sleeper.releaseOldest()

        try await waitUntil("the wait stopped") { !fixture.state.isAwaitingAutomaticReconnect }
        assertTruthfulExhaustion(fixture, receiptID: receiptID, limit: .duration)
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 2, "no burst after the 30 minutes")
    }

    func testReapplyAfterExhaustionStartsANewBudget() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        _ = try await exhaustByBursts(fixture)
        XCTAssertEqual(fixture.state.automaticReconnectExhaustion, .bursts)

        fixture.state.device.selectedDevice = phone
        let reapply = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the manual reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertNil(fixture.state.automaticReconnectExhaustion, "an explicit Reapply ends the exhausted state")
        // A connection loss (as in testAFailedReapplyLocationWaitsAgain) waits again.
        await fixture.injector.failNextApplication(with: LocationInjectionError.endpointUnreachable)
        await reapply.value

        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "a failed Reapply waits again, on a new budget")
        XCTAssertNotEqual(fixture.state.automaticReconnectNotice,
                          AppState.automaticReconnectExhaustedText(.bursts))
        // The Reapply's own burst counts; the rest of the new budget still runs.
        try await failOneAutomaticBurst(fixture)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertNil(fixture.state.automaticReconnectExhaustion)
    }

    // MARK: P0-5: when automatic reconnect is not active, nothing implies it is (owner, 2026-11-30)

    private var uncertainApplicationLabel: String {
        LocationStatusPresentation(
            state: LocationSessionState(application: .uncertain(lastReceipt: nil, reason: "reference")),
            deviceVisible: true, hasUnresolvedClear: false,
            isAwaitingAutomaticReconnect: false, isAutomaticReconnectExhausted: false
        ).applicationLabel
    }

    private func assertNothingSaysReconnecting(
        _ state: AppState, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(state.isAwaitingAutomaticReconnect, file: file, line: line)
        XCTAssertNil(state.automaticReconnectNotice, file: file, line: line)
        let texts = [state.locationPresentation.connectionLabel, state.connectionChipLabel,
                     state.statusMessage ?? "", state.lastError ?? ""]
        for text in texts {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("reconnecting"), text, file: file, line: line)
        }
    }

    /// Option 1: a held location, automatic reconnect off, a Reapply that fails with
    /// "No route to host": Uncertain, no wait, and nothing reads Reconnecting.
    func testAFailedReapplyWithAutomaticReconnectOffNeverShowsReconnecting() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel(), automaticReconnectEnabled: false)
        try seedHeldLocation(fixture)
        XCTAssertTrue(fixture.state.locationReapplyAvailability.isAvailable)
        let waits = await fixture.sleeper.recordedRequests().count

        let reapply = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        // "No route to host" as the bridge classifies it (DevLocationBridge.classifyProviderOutput).
        await fixture.injector.failNextApplication(with: LocationInjectionError.endpointUnreachable)
        await reapply.value
        await settle()

        let waitsAfter = await fixture.sleeper.recordedRequests().count
        XCTAssertEqual(waitsAfter, waits, "no automatic wait")
        XCTAssertEqual(fixture.state.locationPresentation.applicationLabel, uncertainApplicationLabel)
        XCTAssertFalse(fixture.state.locationPresentation.isSpoofing)
        assertNothingSaysReconnecting(fixture.state)
    }

    /// Option 2: a relaunch with an unconfirmed record holds nothing to reapply, and a
    /// Move that fails with "No route to host" starts no wait; nothing reads Reconnecting.
    func testARelaunchWithAnUnconfirmedRecordNeverShowsReconnecting() async throws {
        let source = ProbeCountingManagedSessionSource(deviceID: deviceID)
        let fixture = makeFixture(managedSource: source, tunnelReconnect: liveTunnel())
        fixture.state.device.selectDevice(phone)
        try await waitUntil("the restore asked the helper") { source.probeCount >= 1 }
        try await waitUntil("the provisional session") {
            if case .ready = fixture.state.locationSessionCoordinator.state.connection { return true }
            return false
        }
        XCTAssertEqual(fixture.state.locationPresentation.applicationLabel, uncertainApplicationLabel)
        XCTAssertFalse(fixture.state.locationReapplyAvailability.isAvailable, "nothing held to reapply")

        await fixture.state.reapplyLocation()
        let pendingAfterReapply = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pendingAfterReapply, 0, "an unavailable Reapply sends nothing")
        assertNothingSaysReconnecting(fixture.state)

        let waits = await fixture.sleeper.recordedRequests().count
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)
        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the Move's application") { await fixture.injector.pendingApplicationCount() == 1 }
        // "No route to host" as the bridge classifies it (DevLocationBridge.classifyProviderOutput).
        await fixture.injector.failNextApplication(with: LocationInjectionError.endpointUnreachable)
        await move.value
        await settle()

        let waitsAfter = await fixture.sleeper.recordedRequests().count
        XCTAssertEqual(waitsAfter, waits, "a failed Move with nothing held starts no wait")
        XCTAssertFalse(fixture.state.locationPresentation.isSpoofing)
        assertNothingSaysReconnecting(fixture.state)
    }

    func testMoveAfterExhaustionStartsANewBudget() async throws {
        let fixture = makeFixture()
        _ = try await exhaustByBursts(fixture)
        XCTAssertEqual(fixture.state.automaticReconnectExhaustion, .bursts)

        fixture.state.device.selectedDevice = phone
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)
        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertNil(fixture.state.automaticReconnectExhaustion, "an explicit Move ends the exhausted state")
        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        await move.value
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)

        fixture.state.device.wifiDirectDeviceIds = []
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "a later loss waits again on a new budget")
        XCTAssertNil(fixture.state.automaticReconnectExhaustion)
    }

    func testTheExhaustionTextSaysWhichLimitWasHitInEnglishAndJapanese() throws {
        XCTAssertEqual(AppState.automaticReconnectExhaustedText(.bursts),
                       "PathChanger stopped trying to reconnect after 10 attempts. The phone may still show the last location. Press Reapply to try again, Clear to end it, or Start to reconnect.")
        XCTAssertEqual(AppState.automaticReconnectExhaustedText(.duration),
                       "PathChanger stopped trying to reconnect after 30 minutes. The phone may still show the last location. Press Reapply to try again, Clear to end it, or Start to reconnect.")
        let path = try XCTUnwrap(Bundle.main.path(forResource: "ja", ofType: "lproj"))
        let ja = try XCTUnwrap(Bundle(path: path))
        for key in ["autoReconnect.exhausted.bursts", "autoReconnect.exhausted.duration"] {
            let text = ja.localizedString(forKey: key, value: "MISSING", table: nil)
            XCTAssertNotEqual(text, "MISSING", key)
            XCTAssertTrue(text.contains("「Clear」"), text)
            XCTAssertTrue(text.contains("「Reapply」") && text.contains("「Start」"), text)
        }
        XCTAssertTrue(ja.localizedString(forKey: "autoReconnect.exhausted.bursts", value: nil, table: nil).contains("10"))
        XCTAssertTrue(ja.localizedString(forKey: "autoReconnect.exhausted.duration", value: nil, table: nil).contains("30"))
    }

    /// P0-4: the phone acknowledged the Clear but the helper could not confirm it durably.
    func testAClearThePhoneAcknowledgedButNotDurablyIsUncertainAndNeverBlocksMove() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        await fixture.injector.setClearError(LocationInjectionError.clearedButUnconfirmed("record still lists it"))

        await fixture.state.clearLocation()

        XCTAssertNil(fixture.state.moveBlockedByClear, "an acknowledged Clear never blocks Move")
        XCTAssertEqual(fixture.state.statusMessage, AppState.clearUnconfirmedText)
        guard case .uncertain(let receipt, _) = fixture.state.locationSessionCoordinator.state.application else {
            return XCTFail("got \(fixture.state.locationSessionCoordinator.state.application)")
        }
        XCTAssertNil(receipt)
    }

    func testTheBudgetIsPure() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var budget = AutoReconnectBudget(startedAt: start, heldReceiptID: nil)
        XCTAssertNil(budget.exhaustedLimit(now: start))
        for _ in 1..<AutoReconnectBudget.maxBursts { budget.recordBurst() }
        XCTAssertNil(budget.exhaustedLimit(now: start.addingTimeInterval(1_799)))
        XCTAssertEqual(budget.remainingTime(now: start.addingTimeInterval(1_799)), 1, accuracy: 0.001)
        XCTAssertEqual(budget.exhaustedLimit(now: start.addingTimeInterval(1_800)), .duration)
        budget.recordBurst()
        XCTAssertEqual(budget.exhaustedLimit(now: start), .bursts)
        XCTAssertEqual(budget.remainingTime(now: start.addingTimeInterval(4_000)), 0)
    }

    func testTheTunnelComingBackWakesTheWaitForThePhone() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        // The tunnel came back over a lane no device list shows (remote pairing).
        fixture.state.device.wifiDirectDeviceIds = []

        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("a burst before the 60 s fallback") { fixture.deviceManager.refreshCount >= 1 }
    }

    /// Live 2026-11-03: a relaunched app adopted an orphaned helper that macOS denied the
    /// local network. The bridge replaces such a helper before connecting and keeps the
    /// held session it listed; once the tunnel is live over the new helper, that location
    /// is restored as held, marked lost (stopping the old helper ended it on the phone),
    /// and reapplied before it reads active again.
    func testTheTunnelComingBackThroughAReplacedHelperReappliesTheLocationItHeld() async throws {
        let source = InheritingManagedSessionSource()
        let helperID = UUID()
        source.inherited = ManagedLocationInheritedSession(helperID: helperID, session: ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(deviceID),
            requestID: UUID().uuidString, sessionGeneration: 4, physicalTransport: "Network",
            actualChannel: "usbmuxDirect", endpointClass: "direct",
            coordinate: ManagedLocationHelperCoordinate(latitude: held.latitude, longitude: held.longitude),
            acknowledgedAt: 1_789_000_000
        ))
        let fixture = makeFixture(managedSource: source)

        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertFalse(fixture.state.locationSessionCoordinator.state.application.isActive,
                       "not active before the reapply is acknowledged")
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, held)
        let identity = try await readyIdentity(fixture.state)
        XCTAssertEqual(identity.generation, 5)
        await fixture.injector.releaseNextApplication(session: identity)
        try await waitUntil("held again") { fixture.state.locationSessionCoordinator.state.application.isActive }
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate, held)
        XCTAssertNil(source.inherited, "taken once")

        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 1, "a later tunnel edge reapplies nothing more")
    }

    /// Review 2026-11-04 issue 3: another build's helper was stopped (its location ended on
    /// the phone) and this build's helper did not start. The location reads uncertain with
    /// the bridge's reason, never held and never silently gone, and nothing is sent; the
    /// next successful start's tunnel edge reapplies it as after any replacement.
    func testAFailedLaunchAfterAReplacementShowsTheEndedLocationAsUncertain() async throws {
        let source = InheritingManagedSessionSource()
        source.inherit(ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(deviceID),
            requestID: UUID().uuidString, sessionGeneration: 4, physicalTransport: "Network",
            actualChannel: "usbmuxDirect", endpointClass: "direct",
            coordinate: ManagedLocationHelperCoordinate(latitude: held.latitude, longitude: held.longitude),
            acknowledgedAt: 1_789_000_000
        ))
        let fixture = makeFixture(managedSource: source)
        let reportEnded = try XCTUnwrap(source.onReplacedHelperLocationEnded, "AppState listens for the ended location")
        let text = "The location helper of another PathChanger build was stopped, so the location it held ended"

        reportEnded(text)

        let coordinator = fixture.state.locationSessionCoordinator.state
        guard case .uncertain(let lastReceipt, _) = coordinator.application else {
            return XCTFail("expected uncertain, got \(coordinator.application)")
        }
        XCTAssertEqual(lastReceipt?.coordinate, held)
        XCTAssertEqual(coordinator.desiredLocation, held)
        XCTAssertFalse(coordinator.application.isActive)
        XCTAssertEqual(fixture.state.statusMessage, text)
        XCTAssertNotNil(source.inherited, "kept for the next successful start")
        await settle()
        let sent = await applyCount(fixture.injector)
        XCTAssertEqual(sent, 0, "nothing is sent")

        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        let identity = try await readyIdentity(fixture.state)
        await fixture.injector.releaseNextApplication(session: identity)
        try await waitUntil("held again") { fixture.state.locationSessionCoordinator.state.application.isActive }
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate, held)
    }

    // MARK: A replaced helper's location vs Clear, Stop Tunnel and Move (review 2026-11-03 issue 1)

    private func replacedHelperSession(at coordinate: LocationCoordinate) -> ManagedLocationHelperSession {
        ManagedLocationHelperSession(
            deviceIDSHA256: ManagedLocationHelperSession.deviceIDHash(deviceID),
            requestID: UUID().uuidString, sessionGeneration: 4, physicalTransport: "Network",
            actualChannel: "usbmuxDirect", endpointClass: "direct",
            coordinate: ManagedLocationHelperCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude),
            acknowledgedAt: 1_789_000_000
        )
    }

    private func appliedCoordinates(_ injector: FakeLocationInjector) async -> [LocationCoordinate] {
        await injector.calls().compactMap { if case .apply(let request) = $0 { return request.coordinate }; return nil }
    }

    /// Review 2026-11-03 issue 3: the inherited session was taken before the restore's
    /// guards ran, so a refusal (here another phone selected before the restore ran)
    /// dropped it without a word. It stays until a restore can actually use it.
    func testARefusedRestoreKeepsTheLocationAReplacedHelperHeld() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source)
        source.inherit(replacedHelperSession(at: held))
        let other = Device(id: "00000000-0000000000000009", displayName: "Other iPhone", connectionType: .wifi,
                           productType: "iPhone16,1", productVersion: "27.2", deviceName: "Other iPhone")

        fixture.state.device.onTunnelActiveChanged?(true)
        fixture.state.device.selectedDevice = other
        await settle()
        let refusedApplies = await applyCount(fixture.injector)
        XCTAssertEqual(refusedApplies, 0)
        XCTAssertNotNil(source.inherited, "kept: the restore was refused")

        fixture.state.device.selectedDevice = phone
        await settle()
        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertEqual(applied, [held])
        XCTAssertNil(source.inherited, "taken once the restore could use it")
    }

    /// Clear while the phone is away never reaches the helper ("connection ended" / "not
    /// sent"). The location the replaced helper held must not come back with the tunnel.
    func testAClearThatNeverReachedThePhoneDropsTheLocationAReplacedHelperHeld() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source)
        source.inherit(replacedHelperSession(at: held))

        await fixture.state.clearLocation()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "a cleared location is never reapplied")
        XCTAssertNotEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, held)
        XCTAssertNil(source.inherited, "Clear dropped it")
    }

    /// The stamp alone: a bridge that missed the drop still holds the session, and an
    /// explicit tunnel action lifted Clear's latch. The Clear since inheritance refuses it.
    func testAnInheritedLocationFromBeforeAClearIsRefusedEvenIfTheBridgeKeptIt() async throws {
        let source = InheritingManagedSessionSource()
        source.honoursDiscard = false
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())
        source.inherit(replacedHelperSession(at: held))

        await fixture.state.clearLocation()
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "inherited before the Clear: stale")
        XCTAssertNotEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, held)
    }

    /// Stop Tunnel, then Start (Reconnect tunnel here: Start drives the shared tunnel
    /// manager): the location from before the Stop must not come back.
    func testStopTunnelThenStartSendsNothingAReplacedHelperHeld() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())
        source.inherit(replacedHelperSession(at: held))

        fixture.state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
        XCTAssertNil(source.inherited, "Stop Tunnel dropped it")
    }

    /// A Move to Y while the phone is away fails; its own connect replaced the orphan that
    /// held X. The tunnel coming back must never apply the older X over the newer Y.
    func testAFailedMoveIsNeverOverwrittenByTheOlderLocationAReplacedHelperHeld() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source)
        let newer = LocationCoordinate(latitude: 48.8566, longitude: 2.3522)
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(newer, for: .teleport)

        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }
        source.inherit(replacedHelperSession(at: held))
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        await move.value

        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertEqual(applied, [newer], "only the Move's own attempt; the older X is never sent")
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, newer)
        XCTAssertNil(source.inherited, "the Move dropped it")
    }

    // MARK: A replacement that finishes after the action it should lose to
    // (review 2026-11-03 reconnect-audit-fixes issue 1)

    /// Clear pressed while a tunnel connect is replacing the orphan; the replacement
    /// finishes afterwards. Start (Reconnect tunnel here) and a tunnel-live edge must send
    /// nothing.
    func testAReplacementWhoseAwaitSpansAClearNeverSendsTheClearedLocation() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())

        await fixture.state.clearLocation()
        source.finishReplacement(replacedHelperSession(at: held))
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "the cleared location is never sent")
        XCTAssertNotEqual(fixture.state.locationSessionCoordinator.state.desiredLocation, held)
    }

    /// Clear while the phone is away ("not sent: no connection") never touches the orphan,
    /// which still lists X. A later connect replaces it; Start must not send X.
    func testAClearNotSentFollowedByALaterReplacementAndStartSendsNothing() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())
        await fixture.state.clearLocation()
        await settle()

        source.finishReplacement(replacedHelperSession(at: held))
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
    }

    /// Relaunch after Preserve: the app adopts the orphan only on the first Start, Move or
    /// Refresh. A Clear before that (menu Clear Location, nothing selected: "not sent")
    /// still supersedes what the orphan lists (review 2026-11-03 round 2 issue 1).
    func testAClearBeforeTheOrphanIsFirstAdoptedStillSupersedesItsLocation() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())
        await fixture.state.clearLocation()
        await settle()

        // Start: the bridge adopts the orphan for the first time and replaces it.
        await fixture.state.reconnectTunnel()
        source.inherit(replacedHelperSession(at: held))
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "the cleared location is never sent")
    }

    /// Stop while the tunnel reconnects, during that reconnect's replacement of the orphan.
    /// Stop advanced no counter, so the replacement's stamp passed after Start.
    func testStopWhileReconnectingDuringAReplacementThenStartSendsNothing() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())

        fixture.state.stopTunnelReconnect()
        source.finishReplacement(replacedHelperSession(at: held))
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "Stop superseded the location the orphan held")
    }

    /// Stop Tunnel during an in-flight replacement, then Start.
    func testStopTunnelDuringAReplacementThenStartSendsNothing() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: FakeReconnectTunnel())

        fixture.state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        source.finishReplacement(replacedHelperSession(at: held))
        await fixture.state.reconnectTunnel()
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
    }

    /// A Move to Y fails while its own connect is still replacing the orphan that held X;
    /// the replacement finishes after the Move ended. X must never follow.
    func testAReplacementThatFinishesAfterAFailedMoveNeverSendsTheOlderLocation() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source)
        let newer = LocationCoordinate(latitude: 48.8566, longitude: 2.3522)
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(newer, for: .teleport)

        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        await move.value
        source.finishReplacement(replacedHelperSession(at: held))
        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertEqual(applied, [newer], "only the Move's own attempt")
    }

    /// The legitimate case still works: the helper is replaced while X is held, with no
    /// Clear, Stop or Move in this launch.
    func testAReplacementWithNoClearStopOrMoveSinceStillReappliesItsLocation() async throws {
        let source = InheritingManagedSessionSource()
        let fixture = makeFixture(managedSource: source)
        source.finishReplacement(replacedHelperSession(at: held))

        fixture.state.device.onTunnelActiveChanged?(true)

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertEqual(applied, [held])
    }

    /// Review 2026-11-03 reconnect-audit-fixes issue 2: with no Stop, Move waits for the
    /// reconnect burst it replaces; the phone dropping out meanwhile refuses the Move before
    /// any apply ran. That Move still superseded the location a replaced helper held.
    func testAMoveRefusedWhileItWaitsForTheBurstDropsTheLocationAReplacedHelperHeld() async throws {
        let source = InheritingManagedSessionSource()
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(managedSource: source, tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("burst 1") { await fixture.injector.pendingApplicationCount() == 1 }
        fixture.state.device.selectedDevice = phone
        let older = LocationCoordinate(latitude: 51.5074, longitude: -0.1278)
        source.inherit(replacedHelperSession(at: older))
        fixture.state.activeMode = .teleport

        let move = Task { await fixture.state.startSimulation() }
        // The Move cancelled the wait it replaces (PathChangerApp.swift:1868,
        // `stopAutomaticReconnect(reason: "Move pressed")`) and waits for that burst.
        try await waitUntil("the Move cancelled the reconnect wait") { !fixture.state.isAwaitingAutomaticReconnect }
        // The phone drops out while the Move waits for the burst it replaces.
        fixture.state.device.wifiDirectDeviceIds = []
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        await move.value
        XCTAssertFalse(fixture.state.canStartSimulation, "the Move was refused before any apply")

        // The phone and the tunnel come back.
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        await settle()

        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertFalse(applied.contains(older), "the refused Move superseded it: \(applied)")
    }

    func testTheTunnelComingBackWithNothingAwaitedStartsNothing() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)

        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()

        XCTAssertEqual(fixture.deviceManager.refreshCount, 0)
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
    }

    func testABonjourOnlySightingAlsoTriggersTheReconnect() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.networkAdvertisedDeviceIds = [deviceID]

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        let identity = try await readyIdentity(fixture.state)
        XCTAssertEqual(identity.transport, .wifi)
        await fixture.injector.releaseNextApplication(session: identity)
        try await waitUntil("reconnected") { !fixture.state.isAwaitingAutomaticReconnect }
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)
    }

    /// USB preferred (owner decision 2026-11-06; until Part C): Bonjour now runs in USB
    /// mode, but a phone seen only by Bonjour must not wake the reconnect, which would
    /// retry USB in vain. A USB sighting still does.
    func testInUSBModeABonjourOnlySightingDoesNotTriggerTheReconnect() async throws {
        let fixture = makeFixture()
        fixture.deviceManager.connectionMode = .usb
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.networkAdvertisedDeviceIds = [deviceID]
        try await Task.sleep(nanoseconds: 300_000_000)

        // A futile attempt fails before any application (no USB path) and queues a backoff
        // wait; none may run.
        let waits = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(waits.count, 1, "no reconnect attempt from a Bonjour-only sighting in USB mode")
        let pending = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "still waiting for the phone")

        fixture.state.device.usbDirectDeviceIds = [deviceID]
        try await waitUntil("the reapply over USB") { await fixture.injector.pendingApplicationCount() == 1 }
        let identity = try await readyIdentity(fixture.state)
        XCTAssertEqual(identity.transport, .usb, "USB stays the transport")
        await fixture.injector.releaseNextApplication(session: identity)
        try await waitUntil("reconnected") { !fixture.state.isAwaitingAutomaticReconnect }
    }

    func testFailedBurstsAreRateLimitedWithBackoff() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        // Burst 1: the phone is seen, but the helper fails to apply.
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("burst 1") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        try await waitUntil("the next wait") { await fixture.sleeper.recordedRequests().count == 2 }
        let observed357 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed357, [60, 60])
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)

        // Seen again at once: the next burst waits out the 20 s spacing.
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the spacing wait") { await fixture.sleeper.recordedRequests().count == 3 }
        let observed363 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed363, [60, 60, 20])
        await settle()
        let observed365 = await applyCount(fixture.injector)
        XCTAssertEqual(observed365, 1, "no burst before the spacing elapsed")

        fixture.clock.now = fixture.clock.now.addingTimeInterval(20)
        await fixture.sleeper.releaseOldest()
        try await waitUntil("burst 2") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(code: FakeLocationInjector.genericFailureCode)
        try await waitUntil("the next wait") { await fixture.sleeper.recordedRequests().count == 4 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the spacing wait") { await fixture.sleeper.recordedRequests().count == 5 }
        let observed374 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed374, [60, 60, 20, 120, 40])
        let observed375 = await applyCount(fixture.injector)
        XCTAssertEqual(observed375, 2)
    }

    func testTheFallbackTimerTriesEvenWhenVisibilityNeverUpdates() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        let refreshesBefore = fixture.deviceManager.refreshCount

        await fixture.sleeper.releaseOldest()

        // The burst rediscovers (refresh) and finds no verified transport: it fails and
        // the next fallback wait begins.
        try await waitUntil("the next fallback wait") { await fixture.sleeper.recordedRequests().count == 2 }
        XCTAssertGreaterThan(fixture.deviceManager.refreshCount, refreshesBefore)
        let observed391 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed391, [60, 60])
        let observed392 = await applyCount(fixture.injector)
        XCTAssertEqual(observed392, 0)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
    }

    // MARK: What never reconnects automatically

    func testStopTunnelLatchesUntilReapplyOrMove() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        try seedHeldLocation(fixture)

        fixture.state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        losePhone(fixture)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        await settle()
        let observed407 = await applyCount(fixture.injector)
        XCTAssertEqual(observed407, 0)
        let observed408 = await fixture.sleeper.recordedRequests()
        XCTAssertEqual(observed408, [])

        // Reapply location is explicit: it lifts the latch.
        fixture.state.device.selectedDevice = phone
        let reconnect = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the manual reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        await reconnect.value
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)

        fixture.state.device.wifiDirectDeviceIds = []
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "after Reapply location a later loss waits again")
    }

    func testMoveLiftsTheStopLatch() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        fixture.state.device.onLocationSessionLoss?(.tunnelStoppedByUser)
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)

        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)
        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        await move.value
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)

        fixture.state.device.wifiDirectDeviceIds = []
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
    }

    private final class Finished { var value = false }

    // G5 H1(a): while Stop Tunnel's latch holds, Move is refused before it changes anything
    // (review 2026-11-03 issue 7 had made Move lift the latch).
    func testMoveIsRefusedWhileTheTunnelStopLatchHolds() async throws {
        let tunnel = FakeReconnectTunnel()
        tunnel.isStoppedByUser = true // Stop Tunnel earlier
        let fixture = makeFixture(tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)

        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)
        let finished = Finished()
        let move = Task { await fixture.state.startSimulation(); finished.value = true }
        try await waitUntil("the Move returned or applied") {
            let pending = await fixture.injector.pendingApplicationCount()
            return finished.value || pending > 0
        }

        XCTAssertTrue(tunnel.isStoppedByUser, "Move lifted Stop's latch")
        XCTAssertTrue(tunnel.automaticStarts.isEmpty, "Move started the tunnel while latched")
        XCTAssertTrue(fixture.tunnel.resumedDevices.isEmpty, "Move resumed location commands while latched")
        let pending = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0, "Move applied a location while latched")
        if pending > 0 {
            await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        }
        await move.value
    }

    // G5 H1(a): the latched refusal leaves the location a replaced helper held intact; only an
    // explicit Start then a Move, or a Clear, supersedes it.
    func testAMoveRefusedByTheStopLatchLeavesTheLocationAReplacedHelperHeldIntact() async throws {
        let source = InheritingManagedSessionSource()
        let tunnel = FakeReconnectTunnel()
        tunnel.isStoppedByUser = true // Stop Tunnel earlier
        let fixture = makeFixture(managedSource: source, tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)
        let older = LocationCoordinate(latitude: 51.5074, longitude: -0.1278)
        source.inherit(replacedHelperSession(at: older))

        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)
        let finished = Finished()
        let move = Task { await fixture.state.startSimulation(); finished.value = true }
        try await waitUntil("the Move returned or applied") {
            let pending = await fixture.injector.pendingApplicationCount()
            return finished.value || pending > 0
        }

        XCTAssertTrue(tunnel.isStoppedByUser, "Move lifted Stop's latch")
        XCTAssertEqual(source.discardCount, 0, "the refused Move discarded the inherited location")
        XCTAssertNotNil(source.inheritedHeldSession(for: deviceID), "the inherited location was dropped")
        let pending = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0, "the refused Move applied a location")
        if pending > 0 {
            await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        }
        await move.value

        fixture.state.device.onTunnelActiveChanged?(true)
        await settle()
        let applied = await appliedCoordinates(fixture.injector)
        XCTAssertTrue(applied.allSatisfy { $0 == older }, "a different point replaced the inherited location: \(applied)")
    }

    // G5 C3 / D4: Move is blocked by Stop's latch only while it holds, and the latch is read
    // only when the tunnel reconnect is enabled.
    func testMoveIsBlockedByTheTunnelStopLatchOnlyWhileItHolds() {
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(tunnelReconnect: tunnel)
        XCTAssertFalse(fixture.state.moveBlockedByStopLatch)
        tunnel.isStoppedByUser = true
        XCTAssertTrue(fixture.state.moveBlockedByStopLatch, "Stop's latch must block Move")
        XCTAssertFalse(makeFixture().state.moveBlockedByStopLatch, "without the tunnel reconnect the latch is not read")
    }

    // GUI finding 2: automatic location recovery never starts while Stop's latch holds (bridge suspension stays as a
    // second layer). Called directly: the fixture runs without background services, so the location-event path
    // (automaticRecoveryEnabled) is unreachable here, and with the latch set AutoReconnect refuses before recovery.
    func testLocationRecoveryDoesNotStartWhileTheStopLatchHolds() async throws {
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "test")
        tunnel.isStoppedByUser = true
        var establishCalls = 0
        fixture.state.startLocationRecovery(establishSession: { _, _ in
            establishCalls += 1
            throw CancellationError()
        })
        await settle()
        XCTAssertEqual(establishCalls, 0, "recovery tried to reconnect while Stop's latch holds")
        let pending = await fixture.injector.pendingApplicationCount()
        XCTAssertEqual(pending, 0, "recovery reapplied a location while Stop's latch holds")
    }

    // Control: with the latch clear the same call starts the recovery burst.
    func testLocationRecoveryStartsWhenTheStopLatchIsClear() async throws {
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "test")
        var establishCalls = 0
        fixture.state.startLocationRecovery(establishSession: { _, _ in
            establishCalls += 1
            throw CancellationError()
        })
        try await waitUntil("the burst tried to reconnect") { establishCalls > 0 }
    }

    // GUI finding 1: the latch reason claims an unconfirmed disconnect only when Stop's outcome is unconfirmed.
    func testTheUnconfirmedLatchReasonFollowsTheStopOutcome() {
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(tunnelReconnect: tunnel)
        tunnel.isStoppedByUser = true
        XCTAssertFalse(fixture.state.moveBlockedByStopLatchUnconfirmed, "a confirmed or pending Stop is not unconfirmed")
        tunnel.isStopDisconnectUnconfirmed = true
        XCTAssertTrue(fixture.state.moveBlockedByStopLatchUnconfirmed)
        tunnel.isStoppedByUser = false
        XCTAssertFalse(fixture.state.moveBlockedByStopLatchUnconfirmed, "without the latch nothing is blocked")
    }

    // Review 2026-11-03 issue 1: the pill and Settings could not stop the reconnect.
    func testStopWhileTheTunnelReconnectsStopsTheTunnelAndLatchesTheLocationReconnect() async throws {
        let tunnel = FakeReconnectTunnel()
        let fixture = makeFixture(tunnelReconnect: tunnel)
        try seedHeldLocation(fixture)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        fixture.state.device.wifiDirectDeviceIds = [] // the recovery burst fails fast
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        XCTAssertTrue(fixture.state.isTunnelAutoReconnecting)
        try await waitUntil("waiting for the phone") { fixture.state.isAwaitingAutomaticReconnect }

        fixture.state.stopTunnelReconnect()

        XCTAssertEqual(tunnel.stopCalls, 1)
        XCTAssertFalse(fixture.state.isTunnelAutoReconnecting)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect,
                       "the location reconnect would reopen the helper connection behind the Stop")
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        await settle()
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
    }

    // Review 2026-11-03 issue 9: the reconnector reopened the remembered phone after the
    // user had selected another one.
    func testSelectingAnotherPhoneWhileReconnectingStopsTheTunnelReconnect() async throws {
        let tunnel = FakeReconnectTunnel()
        tunnel.reconnectDeviceId = deviceID
        let fixture = makeFixture(tunnelReconnect: tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        XCTAssertTrue(fixture.state.isTunnelAutoReconnecting)

        // The same phone (discovery re-selecting it) leaves the reconnect alone.
        fixture.state.selectDevice(phone)
        XCTAssertEqual(tunnel.stopCalls, 0)

        let other = Device(id: "00000000-0000000000000009", displayName: "Second iPhone", connectionType: .usb,
                           productType: "iPhone16,2", productVersion: "18.0", deviceName: "Second iPhone")
        fixture.state.device.availableDevices = [phone, other]
        fixture.state.selectDevice(other)

        XCTAssertEqual(tunnel.stopCalls, 1)
        XCTAssertFalse(fixture.state.isTunnelAutoReconnecting)
        let message = try XCTUnwrap(fixture.state.statusMessage)
        XCTAssertTrue(message.contains("Stopped reconnecting"), message)
        XCTAssertTrue(message.contains("Second iPhone"), message)
    }

    // Review 2026-11-03 issue 6: an automatic tunnel attempt that replaced a stalled helper
    // connection reported a new loss in the middle of the recovery burst's reapply, which
    // dropped the burst's pending request and failed a reapply the phone had applied.
    func testAConnectionReplacedDuringARecoveryBurstDoesNotFailTheBurst() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")
        fixture.state.startLocationRecovery(strategy: oneAttempt) { [deviceID] _, previous in
            LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi, endpointClass: .direct,
                                    generation: (previous?.generation ?? 1) + 1)
        }
        try await waitUntil("the burst's reapply") { await fixture.injector.pendingApplicationCount() == 1 }

        fixture.state.helperConnectionReplaced(deviceId: deviceID)

        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        try await waitUntil("the burst applied") {
            fixture.state.locationSessionCoordinator.state.application.isActive
        }
    }

    // Part C S2 (F13): the injection-failure path (`DeviceStateManager.connectionLost()`)
    // reports one loss. The old reconnect loop reported the same loss again a moment
    // later; landing inside the recovery burst the first one started, it dropped the
    // burst's pending request, so the reapply the phone applied was rejected.
    func testAConnectionLostReportsOneLossAndItsRecoveryBurstReapplies() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        var losses: [LocationSessionLossEvent] = []
        let appStateHandler = fixture.state.device.onLocationSessionLoss
        fixture.state.device.onLocationSessionLoss = { event in
            losses.append(event)
            appStateHandler?(event)
        }

        fixture.state.device.connectionLost()

        XCTAssertEqual(fixture.state.device.connectionStatus, .disconnected)
        try await waitUntil("the burst's reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await settle() // where the old loop's second loss event landed, mid-burst
        XCTAssertEqual(losses, [.selectedDeviceLost(stableDeviceID: deviceID)])

        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        try await waitUntil("the burst applied") {
            fixture.state.locationSessionCoordinator.state.application.isActive
        }
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt?.sessionGeneration, 2,
                       "the burst's own reapply was accepted, not rejected as noPendingRequest")
        XCTAssertEqual(losses.count, 1)
    }

    func testAConnectionReplacedOutsideABurstIsStillALoss() throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)
        fixture.state.device.wifiDirectDeviceIds = [] // the recovery burst fails fast

        fixture.state.helperConnectionReplaced(deviceId: deviceID)

        XCTAssertFalse(fixture.state.locationSessionCoordinator.state.application.isActive)
    }

    // Review 2026-11-03 issue 4: a helper mount can hold Move for minutes and further
    // clicks were dropped with only a log line.
    func testMoveSaysItIsPreparingTheIPhoneAndAFurtherClickSaysItIsStillPreparing() async throws {
        let gate = ReconnectTestGate()
        let fixture = makeFixture(ddiRunner: { _ in
            await gate.wait()
            return #"[{"DiskImageType": "Personalized"}]"#
        })
        try seedHeldLocation(fixture)
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(held, for: .teleport)

        let move = Task { await fixture.state.startSimulation() }
        try await waitUntil("the preparing status") {
            fixture.state.statusMessage == AppState.preparingDeviceForLocationText
        }
        await fixture.state.startSimulation()
        XCTAssertEqual(fixture.state.statusMessage, AppState.stillPreparingDeviceForLocationText)

        await gate.open()
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertNotEqual(fixture.state.statusMessage, AppState.stillPreparingDeviceForLocationText)
        XCTAssertNotEqual(fixture.state.statusMessage, AppState.preparingDeviceForLocationText)
        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        await move.value
    }

    func testAStagedPointAfterASuccessfulClearIsNeverSentAutomatically() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        await fixture.state.clearLocation(reconcilingConnection: false)
        XCTAssertNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        // The Clear-staging lane stages the last point as desired, with no receipt.
        fixture.state.locationSessionCoordinator.select(held, mode: .teleport)

        losePhone(fixture)
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        await settle()
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        let observed464 = await applyCount(fixture.injector)
        XCTAssertEqual(observed464, 0)
    }

    func testClearDuringTheWaitCancelsItAndNothingIsAppliedAfter() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        await fixture.state.clearLocation(reconcilingConnection: false)

        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertNil(fixture.state.device.awaitedReconnectDeviceID)
        try await waitUntil("the fallback timer cancelled") { await fixture.sleeper.pendingCount() == 0 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        fixture.state.device.onLocationSessionLoss?(.tunnelHealthLost)
        await settle()
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect,
                       "a Clear the phone could not confirm must not be undone by a reapply")
        let observed483 = await applyCount(fixture.injector)
        XCTAssertEqual(observed483, 0)
    }

    func testReapplyLocationSupersedesTheWait() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.selectedDevice = phone
        let reconnect = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the manual reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        try await waitUntil("the fallback timer cancelled") { await fixture.sleeper.pendingCount() == 0 }
        await fixture.injector.releaseNextApplication(session: try await readyIdentity(fixture.state))
        await reconnect.value

        XCTAssertTrue(fixture.state.locationSessionCoordinator.state.application.isActive)
        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        await settle()
        let observed503 = await applyCount(fixture.injector)
        XCTAssertEqual(observed503, 1)
    }

    func testAFailedReapplyLocationWaitsAgain() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        fixture.state.device.selectedDevice = phone
        let reconnect = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the manual reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(with: LocationInjectionError.endpointUnreachable)
        await reconnect.value

        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
    }

    /// P0-3, owner-approved 2026-11-29: after recovery stopped on an unconfirmed close, an
    /// explicit Reapply may restart the automatic wait. While it waits the GUI keeps the
    /// location uncertain, says the old connection may still hold it, and never reads Ready.
    func testAReapplyAfterAnUnconfirmedCloseWaitsWithTheLocationUncertainNeverReady() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("burst 1") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(
            with: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed"))
        try await waitUntil("the wait stopped") { !fixture.state.isAwaitingAutomaticReconnect }
        XCTAssertTrue(fixture.state.locationSessionCoordinator.previousConnectionMayHoldLocation)

        fixture.state.device.selectedDevice = phone
        let reapply = Task { await fixture.state.reapplyLocation() }
        try await waitUntil("the explicit reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.failNextApplication(
            with: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("still unconfirmed"))
        await reapply.value

        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "an explicit Reapply restarts the wait")
        XCTAssertEqual(fixture.state.automaticReconnectNotice, AppState.automaticReconnectOldConnectionText)
        let presentation = fixture.state.locationPresentation
        XCTAssertEqual(presentation.applicationLabel, "Uncertain")
        XCTAssertFalse(presentation.isSpoofing)
        XCTAssertNil(presentation.appliedCoordinate)
        XCTAssertEqual(presentation.connectionLabel, "Reconnecting")
        XCTAssertFalse(presentation.connectionLabel.localizedCaseInsensitiveContains("ready"))
        XCTAssertNotNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
    }

    func testABurstCancelledWhileRebuildingTheSessionSendsNothing() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")
        let gate = ReconnectTestGate()
        let entered = ReconnectTestFlag()
        let recovered = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                                endpointClass: .unresolved, generation: 2)
        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in
            entered.value = true
            await gate.wait()
            return recovered
        }
        try await waitUntil("the burst rebuilding the session") { entered.value }

        // Clear cancels the burst and waits for it while it is still rebuilding.
        let clear = Task { await fixture.state.clearLocation(reconcilingConnection: false) }
        await settle()
        await gate.open()
        await settle()

        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0, "a cancelled burst must not send the location")
        await fixture.injector.cancelNextApplication()
        await clear.value
    }

    // MARK: Movement after recovery

    func testRecoveryDoesNotLeaveMovementMovingWithNoEngine() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        let coordinator = fixture.state.locationSessionCoordinator
        coordinator.beginMovement(.multiSpot)
        coordinator.connectionLost(reason: "Tunnel health lost")
        XCTAssertEqual(coordinator.state.movement, .paused(.multiSpot))
        let recovered = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                                endpointClass: .unresolved, generation: 2)

        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in recovered }
        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.releaseNextApplication(session: recovered)
        try await waitUntil("recovered") { coordinator.state.application.isActive }

        XCTAssertEqual(coordinator.state.movement, .idle, "no engine survives a loss; the location holds")
        XCTAssertFalse(fixture.state.isMovementEngineRunning)
    }

    // MARK: Review 2026-11-02 (semantic-review/2026-11-02-135207-review.md)

    /// Finding 1: after a confirmed Clear the staged point is desired with no receipt.
    /// Reapply location has nothing to reapply and sends nothing (5.2), and Clear's latch
    /// holds.
    func testReapplyAfterAConfirmedClearDoesNotSendTheStagedPoint() async throws {
        let fixture = makeFixture(tunnelReconnect: liveTunnel())
        try seedHeldLocation(fixture)
        await fixture.state.clearLocation(reconcilingConnection: false)
        XCTAssertEqual(fixture.state.stagedStartAfterClear, held)
        XCTAssertNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Wi-Fi lost")

        let done = ReconnectTestFlag()
        let reconnect = Task { @MainActor in
            await fixture.state.reapplyLocation()
            done.value = true
        }
        XCTAssertEqual(fixture.state.locationReapplyAvailability,
                       .unavailable(reason: "Nothing to reapply: no location is held"))
        try await waitUntil("Reapply finished or sent something") {
            if done.value { return true }
            return await fixture.injector.pendingApplicationCount() > 0
        }
        let applies = await applyCount(fixture.injector)
        if applies > 0 { await fixture.injector.cancelNextApplication() }
        await reconnect.value

        XCTAssertEqual(applies, 0, "Reapply after Clear must not spoof the staged point")
        XCTAssertEqual(fixture.state.stagedStartAfterClear, held, "the point stays staged")
        XCTAssertTrue(fixture.state.isAutomaticReconnectLatchedByUser,
                      "nothing was reapplied, so Clear's hold on automatic reconnect stays")
    }

    /// Finding 2: a burst must pass the Developer Disk Image gate before it reapplies.
    func testABurstChecksTheDiskImageBeforeItReapplies() async throws {
        let recorder = DDICommandRecorder()
        let fixture = makeFixture(ddiRunner: { command in
            await recorder.record(command, appliesSoFar: 0)
            return "[{\"image\":\"DeveloperDiskImage\"}]"
        })
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")
        let recovered = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                                endpointClass: .unresolved, generation: 2)

        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in recovered }

        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        let commandsBeforeApply = await recorder.commands
        XCTAssertEqual(commandsBeforeApply.count, 1, "the mount status is checked before the reapply")
        await fixture.injector.releaseNextApplication(session: recovered)
        try await waitUntil("recovered") { fixture.state.locationSessionCoordinator.state.application.isActive }
    }

    func testABurstWhoseDiskImageMountFailsIsAFailedAttemptNotActive() async throws {
        let recorder = DDICommandRecorder()
        let fixture = makeFixture(ddiRunner: { command in
            await recorder.record(command, appliesSoFar: 0)
            throw DDIRunnerFailure()
        })
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")
        let recovered = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                                endpointClass: .unresolved, generation: 2)

        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in recovered }

        try await waitUntil("the burst ended or reapplied") {
            if fixture.state.isAwaitingAutomaticReconnect { return true }
            return await fixture.injector.pendingApplicationCount() > 0
        }
        let applies = await applyCount(fixture.injector)
        let commands = await recorder.commands
        let wasActive = fixture.state.locationSessionCoordinator.state.application.isActive
        if applies > 0 { await fixture.injector.cancelNextApplication() }

        XCTAssertFalse(commands.isEmpty, "the burst asks for the Developer Disk Image")
        XCTAssertEqual(applies, 0, "a failed mount sends nothing; DVT would no-op on the phone")
        XCTAssertFalse(wasActive)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect, "the failed burst waits again")
    }

    /// Finding 3: Clear is the GUI's way to stop the wait. The phone is unreachable, so
    /// the Clear cannot be confirmed: the wait stops, the location stays Uncertain, Move
    /// is not wedged, and the message says what is true.
    func testClearIsOfferedWhileWaitingAndStopsTheWaitHonestly() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }

        XCTAssertTrue(fixture.state.locationPresentation.canClear, "Clear must be usable while waiting")
        await fixture.state.clearLocation()

        XCTAssertFalse(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertTrue(fixture.state.isAutomaticReconnectLatchedByUser)
        guard case .uncertain(let receipt, _) = fixture.state.locationSessionCoordinator.state.application else {
            return XCTFail("the phone may still hold the location: Uncertain, not idle or active")
        }
        XCTAssertEqual(receipt?.coordinate, held)
        XCTAssertNil(fixture.state.moveBlockedByClear, "an unreachable phone must not wedge Move")
        let message = fixture.state.statusMessage ?? ""
        XCTAssertTrue(message.contains("Stopped reconnecting"), message)
        XCTAssertTrue(message.contains("Reconnect"), message)
        let clears = await fixture.injector.calls().filter { if case .clear = $0 { return true }; return false }
        XCTAssertEqual(clears.count, 0, "nothing can reach the phone without a connection")

        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        await settle()
        let applies = await applyCount(fixture.injector)
        XCTAssertEqual(applies, 0)
    }

    /// Finding 4: the chip says Reconnecting while PathChanger waits, Lost after.
    func testTheConnectionChipSaysReconnectingWhileWaiting() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)

        XCTAssertEqual(fixture.state.locationPresentation.connectionLabel, "Reconnecting")
        XCTAssertNil(fixture.state.selectedDevice, "discovery deselected the phone")
        XCTAssertEqual(fixture.state.connectionChipLabel, "Reconnecting", "not Unavailable while waiting")

        await fixture.state.stopAutomaticReconnect(reason: "test")
        XCTAssertEqual(fixture.state.locationPresentation.connectionLabel, "Lost")
    }

    /// Finding 5: Move waits for an in-flight burst, then re-checks readiness.
    func testAMoveThatWaitedOnABurstRechecksReadiness() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the burst's reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        XCTAssertTrue(fixture.state.canStartSimulation)

        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(LocationCoordinate(latitude: 35.68, longitude: 139.66), for: .teleport)
        let done = ReconnectTestFlag()
        let move = Task { @MainActor in
            await fixture.state.startSimulation()
            done.value = true
        }
        await settle()
        // The phone leaves again while Move waits for the burst's helper command.
        fixture.state.device.wifiDirectDeviceIds = []
        await fixture.injector.failNextApplication(with: LocationInjectionError.endpointUnreachable)
        try await waitUntil("Move returned or sent") {
            if done.value { return true }
            return await fixture.injector.pendingApplicationCount() > 0
        }
        let applies = await applyCount(fixture.injector)
        if !done.value { await fixture.injector.cancelNextApplication() }
        await move.value

        XCTAssertEqual(applies, 1, "only the burst's reapply; Move must not send to a phone that is not ready")
    }

    /// Finding 5: Quit cancels an in-flight burst and does not wait out its helper command.
    func testQuitDoesNotBlockOnAnInFlightBurst() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the burst's reapply") { await fixture.injector.pendingApplicationCount() == 1 }

        let done = ReconnectTestFlag()
        let quit = Task { @MainActor () -> LocationQuitPreparationResult in
            let result = await fixture.state.prepareForQuitWithoutLocation()
            done.value = true
            return result
        }
        let deadline = Date().addingTimeInterval(4)
        while !done.value, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let finishedInTime = done.value
        if !finishedInTime { await fixture.injector.cancelNextApplication() }
        let result = await quit.value

        XCTAssertTrue(finishedInTime, "Quit must not wait out the helper's command timeout")
        XCTAssertEqual(result, .terminate)
    }

    /// Finding 6: the helper-record restore must not run while a burst owns the session.
    func testHelperRecordRestoreDoesNotRaceABurst() async throws {
        let source = ProbeCountingManagedSessionSource(deviceID: deviceID)
        let fixture = makeFixture(managedSource: source)
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.connectionLost(reason: "Tunnel health lost")
        await settle()
        let probesBefore = source.probeCount
        let gate = ReconnectTestGate()
        let reselected = ReconnectTestFlag()
        let recovered = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                                endpointClass: .unresolved, generation: 2)
        let phone = self.phone
        fixture.state.startLocationRecovery(strategy: oneAttempt) { _, _ in
            // The burst re-selects the phone (as `establishRecoverySession` does)...
            fixture.state.device.selectDevice(phone)
            reselected.value = true
            await gate.wait()
            return recovered
        }
        try await waitUntil("the burst re-selected the phone") { reselected.value }
        await settle()

        XCTAssertEqual(source.probeCount, probesBefore, "...and the restore must not probe or adopt meanwhile")
        await gate.open()
        try await waitUntil("the reapply") { await fixture.injector.pendingApplicationCount() == 1 }
        await fixture.injector.releaseNextApplication(session: recovered)
        try await waitUntil("recovered") { fixture.state.locationSessionCoordinator.state.application.isActive }
    }

    /// Finding 7: a wait whose session moved to another device waits for that device.
    func testAWaitRearmsForANewlyLostDevice() async throws {
        let otherID = "00000000-0000000000000009"
        let other = Device(id: otherID, displayName: "Second iPhone", connectionType: .wifi,
                           productType: "iPhone16,1", productVersion: "27.2", deviceName: "Second iPhone")
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)
        try await waitUntil("the fallback timer") { await fixture.sleeper.pendingCount() == 1 }
        XCTAssertEqual(fixture.state.device.awaitedReconnectDeviceID, deviceID)

        // The user moved to a second phone, and that phone's session was lost too.
        let coordinator = fixture.state.locationSessionCoordinator
        fixture.state.device.availableDevices = [phone, other]
        fixture.state.device.selectedDevice = other
        coordinator.connectionReady(LocationSessionIdentity(stableDeviceID: otherID, transport: .wifi,
                                                            endpointClass: .direct, generation: 5))
        coordinator.connectionLost(reason: "Second phone lost")
        XCTAssertEqual(coordinator.recoverableDeviceID, otherID)

        // The first phone shows up: the loop wakes and finds the session moved on.
        fixture.state.device.wifiDirectDeviceIds = [deviceID]
        try await waitUntil("the wait re-armed for the second phone or ended") {
            fixture.state.device.awaitedReconnectDeviceID != deviceID
        }
        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertEqual(fixture.state.device.awaitedReconnectDeviceID, otherID)
    }

    /// Finding 11: no engine runs while waiting, so Movement is not Paused.
    func testMovementIsIdleWhileWaiting() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        fixture.state.locationSessionCoordinator.beginMovement(.multiSpot)
        losePhone(fixture)

        XCTAssertTrue(fixture.state.isAwaitingAutomaticReconnect)
        XCTAssertEqual(fixture.state.locationSessionCoordinator.state.movement, .idle)
        XCTAssertNotNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt,
                        "the location holds")
    }

    /// Finding 8: a held but uncertain location is not "Staged".
    func testAnUncertainHeldLocationIsNotMarkedStaged() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        losePhone(fixture)

        let marker = try XCTUnwrap(fixture.state.locationMarker)
        XCTAssertEqual(marker.coordinate, held)
        XCTAssertEqual(marker.accessibilityLabel, "Location uncertain")
    }

    /// Finding 9: a step the phone applied while Clear drained its producers is the last
    /// spoofed point, so it is what Clear stages.
    func testClearStagesAPointAppliedDuringItsDrain() async throws {
        let fixture = makeFixture()
        try seedHeldLocation(fixture)
        let next = LocationCoordinate(latitude: 35.70, longitude: 139.70)
        fixture.state.activeMode = .teleport
        fixture.state.stageLocation(next, for: .teleport)
        let move = Task { @MainActor in await fixture.state.startSimulation() }
        try await waitUntil("the Move apply") { await fixture.injector.pendingApplicationCount() == 1 }

        let clear = Task { @MainActor in await fixture.state.clearLocation(reconcilingConnection: false) }
        await settle()
        let session = LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                              endpointClass: .direct, generation: 1)
        await fixture.injector.releaseNextApplication(session: session)
        await clear.value
        await move.value

        XCTAssertNil(fixture.state.locationSessionCoordinator.state.lastAcknowledgedReceipt)
        XCTAssertEqual(fixture.state.stagedStartAfterClear, next)
    }
}

// MARK: - DeviceStateManager

@MainActor
final class AutomaticReconnectDeviceStateTests: XCTestCase {
    private let deviceID = "00008130-0011223344556677"
    private var phone: Device {
        Device(id: deviceID, displayName: "Owner iPhone", connectionType: .wifi,
               productType: "iPhone17,1", productVersion: "27.2", deviceName: "Owner iPhone")
    }
    private var previous: LocationSessionIdentity {
        LocationSessionIdentity(stableDeviceID: deviceID, transport: .wifi,
                                endpointClass: .remoteServiceDiscovery, generation: 3)
    }

    private final class RefreshRecordingDeviceManager: DeviceManager {
        private(set) var refreshes = 0
        private(set) var browseDecisions: [Bool] = []
        override func refreshDevices() async {}
        override func refreshTransportAvailability(
            browseBonjour shouldBrowse: (Set<String>, Set<String>) -> Bool = { _, _ in true }
        ) async {
            refreshes += 1
            browseDecisions.append(shouldBrowse([], []))
        }
    }

    private func manager(mode: DeviceManager.ConnectionMode) -> (DeviceStateManager, RefreshRecordingDeviceManager) {
        let deviceManager = RefreshRecordingDeviceManager(startBackgroundServices: false)
        deviceManager.connectionMode = mode
        return (DeviceStateManager(deviceManager: deviceManager, startBackgroundServices: false), deviceManager)
    }

    func testTheAwaitedPhoneIsStillPolledAndBrowsedWithNothingSelected() async {
        let (manager, deviceManager) = manager(mode: .wifi)
        XCTAssertNil(manager.selectedDevice)
        manager.awaitedReconnectDeviceID = deviceID

        await manager.refreshTransportAvailabilityIfNeeded(now: Date(timeIntervalSinceReferenceDate: 8_000_000))

        XCTAssertEqual(deviceManager.refreshes, 1)
        XCTAssertEqual(deviceManager.browseDecisions, [true], "Bonjour is browsed for the awaited phone")
    }

    func testABonjourOnlyPhoneRecoversOverWiFiInWiFiMode() async throws {
        let (manager, _) = manager(mode: .wifi)
        manager.availableDevices = [phone]
        manager.networkAdvertisedDeviceIds = [deviceID]

        let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 1)

        XCTAssertEqual(candidate.transport, .wifi)
        XCTAssertEqual(candidate.generation, 4)
        XCTAssertEqual(manager.selectedDevice?.id, deviceID)
    }

    /// P0-3 (PRD §7.4): USB preferred asks for USB on its three preferred attempts
    /// whatever discovery shows; its only Wi-Fi alternate is a usbmux Network route, so a
    /// Bonjour-only sighting never crosses to Wi-Fi. (Replaces "does not recover", which
    /// asserted a throw on the first attempt: the preferred attempt now asks the helper.)
    func testABonjourOnlyPhoneInUSBModeIsAskedForUSBAndNeverCrossesToWiFi() async throws {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.networkAdvertisedDeviceIds = [deviceID]

        let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 1)
        XCTAssertEqual(candidate.transport, .usb, "the preferred attempt asks for USB")

        do {
            _ = try await manager.establishRecoverySession(previous: previous, attempt: 4)
            XCTFail("USB preferred must not fall back to a Bonjour-only Wi-Fi route")
        } catch {}
    }

    // MARK: P0-3 - recovery honours the Preferred Connection, then the alternate

    func testTheRecoveryPolicyTriesThePreferenceThreeTimesThenTheAlternate() {
        XCTAssertEqual(DeviceStateManager.preferredRecoveryAttempts, 3)
        for attempt in 1...3 {
            XCTAssertEqual(DeviceStateManager.recoveryTransport(attempt: attempt, preferred: .usb), .usb)
            XCTAssertEqual(DeviceStateManager.recoveryTransport(attempt: attempt, preferred: .wifi), .wifi)
        }
        for attempt in 4...10 {
            XCTAssertEqual(DeviceStateManager.recoveryTransport(attempt: attempt, preferred: .usb), .wifi)
            XCTAssertEqual(DeviceStateManager.recoveryTransport(attempt: attempt, preferred: .wifi), .usb)
        }
    }

    func testUSBPreferenceIsTriedFirstEvenWhenUsbmuxListsTheWiFiRoute() async throws {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.wifiDirectDeviceIds = [deviceID]

        for attempt in 1...3 {
            let candidate = try await manager.establishRecoverySession(previous: previous, attempt: attempt)
            XCTAssertEqual(candidate.transport, .usb, "attempt \(attempt) asks for the preference")
            XCTAssertEqual(candidate.generation, 4)
            XCTAssertEqual(candidate.endpointClass, .unresolved)
        }
    }

    func testWiFiPreferenceIsTriedFirstEvenWhenACableIsSeen() async throws {
        let (manager, _) = manager(mode: .wifi)
        manager.availableDevices = [phone]
        manager.usbDirectDeviceIds = [deviceID]

        for attempt in 1...3 {
            let candidate = try await manager.establishRecoverySession(previous: previous, attempt: attempt)
            XCTAssertEqual(candidate.transport, .wifi, "attempt \(attempt) asks for the preference")
        }
    }

    func testAfterThreeUSBAttemptsRecoveryFallsBackToTheUsbmuxNetworkRoute() async throws {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.wifiDirectDeviceIds = [deviceID]

        let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 4)

        XCTAssertEqual(candidate.transport, .wifi)
        XCTAssertEqual(manager.selectedDevice?.connectionType, .wifi)
    }

    func testAfterThreeWiFiAttemptsRecoveryFallsBackToTheCable() async throws {
        let (manager, _) = manager(mode: .wifi)
        manager.availableDevices = [phone]
        manager.usbDirectDeviceIds = [deviceID]

        let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 4)

        XCTAssertEqual(candidate.transport, .usb)
        XCTAssertEqual(manager.selectedDevice?.connectionType, .usb)
    }

    func testWiFiPreferenceWithNoCableHasNoAlternate() async {
        let (manager, _) = manager(mode: .wifi)
        manager.availableDevices = [phone]
        manager.wifiDirectDeviceIds = [deviceID]
        manager.networkAdvertisedDeviceIds = [deviceID]

        do {
            _ = try await manager.establishRecoverySession(previous: previous, attempt: 4)
            XCTFail("the USB alternate needs a cable usbmux lists")
        } catch {}
    }

    func testThePreferenceDoesNotChangeWhileRecoveryUsesTheAlternate() async throws {
        let (manager, deviceManager) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.wifiDirectDeviceIds = [deviceID]

        _ = try await manager.establishRecoverySession(previous: previous, attempt: 4)

        XCTAssertEqual(deviceManager.connectionMode, .usb, "recovery never rewrites the preference (§7.4)")
    }

    /// The helper's own open connection to the phone is a measurement, not a guess: it
    /// counts as a sighting (lane 5 reaches a phone at a rotating address that no usbmux
    /// or mobdev2 list shows, live 2026-11-03). It never picks the transport and never
    /// qualifies the alternate.
    private func withLiveHelperConnection(for id: String, _ body: () async throws -> Void) async rethrows {
        TunneldManager.shared.tunnelInfo = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: id)
        defer { TunneldManager.shared.tunnelInfo = nil }
        try await body()
    }

    func testALiveHelperConnectionCountsAsASightingForThePreferredAttempt() async throws {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.isTunneldRunning = true

        try await withLiveHelperConnection(for: deviceID) {
            let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 1)
            XCTAssertEqual(candidate.transport, .usb, "the live Wi-Fi helper connection does not pick the transport")
        }
    }

    func testALiveHelperConnectionDoesNotQualifyTheAlternate() async {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]
        manager.isTunneldRunning = true

        await withLiveHelperConnection(for: deviceID) {
            do {
                _ = try await manager.establishRecoverySession(previous: previous, attempt: 4)
                XCTFail("the Wi-Fi alternate needs the usbmux Network route")
            } catch {}
        }
    }

    func testAHelperConnectionToAnotherPhoneIsNotASighting() async {
        let (manager, _) = manager(mode: .wifi)
        manager.availableDevices = [phone]
        manager.isTunneldRunning = true

        await withLiveHelperConnection(for: "00008130-0000000000000000") {
            do {
                _ = try await manager.establishRecoverySession(previous: previous, attempt: 1)
                XCTFail("another phone's connection says nothing about this one")
            } catch {}
        }
    }

    func testAPhoneNoSourceSeesIsNotAskedFor() async {
        let (manager, _) = manager(mode: .usb)
        manager.availableDevices = [phone]

        do {
            _ = try await manager.establishRecoverySession(previous: previous, attempt: 1)
            XCTFail("no discovery source sees the phone")
        } catch {}
    }

    /// One recovery owner: only AppState's burst closure rebuilds a recovery session, and
    /// it hands the burst's attempt number through (the order depends on it).
    func testOnlyTheRecoveryBurstClosureEstablishesARecoverySession() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PathChanger")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let source = try String(contentsOf: url, encoding: .utf8)
            for line in source.components(separatedBy: "\n")
            where line.contains(".establishRecoverySession(") {
                callers.append("\(relative): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(callers, [
            "PathChangerApp.swift: return try await self.device.establishRecoverySession(previous: previous, attempt: attempt)",
        ])
    }

    func testARememberedPhoneMissingFromTheListRecoversWhenReachable() async throws {
        let (manager, _) = manager(mode: .wifi)
        manager.selectedDevice = phone
        manager.selectedDevice = nil
        manager.availableDevices = []
        manager.wifiDirectDeviceIds = [deviceID]

        let candidate = try await manager.establishRecoverySession(previous: previous, attempt: 1)

        XCTAssertEqual(candidate.stableDeviceID, deviceID)
        XCTAssertEqual(manager.selectedDevice?.id, deviceID)
        XCTAssertEqual(manager.selectedDevice?.displayName, "Owner iPhone")
        XCTAssertEqual(manager.selectedDevice?.deviceName, "Owner iPhone")
    }
}

// MARK: - Tunnel auto-reconnect (live 2026-11-03)

// Monitor 2026-11-03, Wi-Fi, cable unplugged: a health failure left the tunnel in Error
// and nothing reopened it until the owner pressed Start, minutes after the phone was back
// (Bonjour 01:11:35, usbmux 01:11:43, Start 01:13:04). Reconnect on a live tunnel stopped
// it ("running -> stopping -> idle") and the owner needed 2-3 clicks.

/// A tunnel lifecycle the tests drive by hand.
@MainActor
final class FakeReconnectTunnel: TunnelReconnectControlling {
    @Published var state: TunnelState = .idle
    var isStopDisconnectUnconfirmed = false
    var preferredMode: TunnelMode = .wifi {
        didSet { controlChanges.send() }
    }
    var isStoppedByUser = false
    var reconnectDeviceId: String? = "00008130-0011223344556677"
    var lastError: String?
    /// What an automatic start ends in.
    var automaticStartResult: TunnelState = .error("not visible")
    /// The error an automatic start that fails leaves behind.
    var automaticStartError: String?
    var reconnectGate: ReconnectTestGate?
    /// Holds an automatic start in flight (state `.starting`) until opened.
    var automaticStartGate: ReconnectTestGate?
    private(set) var automaticStarts: [String] = []
    private(set) var reconnectCalls: [String?] = []
    private(set) var stopCalls = 0
    private let controlChanges = PassthroughSubject<Void, Never>()

    var lifecycleState: TunnelState { state }
    var lifecycleStatePublisher: AnyPublisher<TunnelState, Never> { $state.eraseToAnyPublisher() }
    var reconnectControlChanges: AnyPublisher<Void, Never> { controlChanges.eraseToAnyPublisher() }

    func startTunnelAutomatically(deviceId: String) async {
        automaticStarts.append(deviceId)
        lastError = nil
        state = .starting
        await Task.yield()
        await automaticStartGate?.wait()
        if case .error = automaticStartResult { lastError = automaticStartError }
        state = automaticStartResult
    }

    func reconnectTunnel(deviceId: String?) async {
        reconnectCalls.append(deviceId)
        await reconnectGate?.wait()
    }

    /// Like `TunneldManager.stopTunnel()`: latches, and from idle the state machine
    /// ignores the Stop (no transition).
    func stopTunnel() {
        stopCalls += 1
        isStoppedByUser = true
        if state != .idle {
            state = .stopping
            state = .idle
        }
        controlChanges.send()
    }
}

@MainActor
final class TunnelAutoReconnectPolicyTests: XCTestCase {
    private let id = "00008130-0011223344556677"

    private func inputs(
        enabled: Bool = true, mode: TunnelMode = .wifi, stopped: Bool = false,
        tunnel: TunnelState = .error("Health check failed"), device: String?? = .none,
        becameVisible: Bool = false, since: TimeInterval = 0, failures: Int = 0
    ) -> TunnelAutoReconnectPolicy.Inputs {
        TunnelAutoReconnectPolicy.Inputs(
            isEnabled: enabled,
            mode: mode,
            isStoppedByUser: stopped,
            tunnel: tunnel,
            deviceID: device ?? id,
            phoneBecameVisible: becameVisible,
            secondsSinceLastTry: since,
            failedAttempts: failures
        )
    }

    func testEveryRefusalHasItsReason() {
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(enabled: false)), .stop(.disabled))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(stopped: true)), .stop(.stoppedByUser))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(tunnel: .running)), .stop(.connected))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(device: .some(nil))), .stop(.noDevice))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(device: "192.0.2.177")), .stop(.noDevice),
                       "an endpoint alias is not a UDID the helper can open")
    }

    func testAStartOrStopInFlightIsNeverOverlapped() {
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(tunnel: .starting, becameVisible: true, since: 60)), .busy)
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(tunnel: .stopping, since: 60)), .busy)
    }

    func testEveryHelperModeReconnectsFromErrorOrIdle() {
        for mode in [TunnelMode.usb, .wifi] {
            XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(mode: mode, since: 5)), .attempt(deviceID: id))
            XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(mode: mode, tunnel: .idle, since: 5)),
                           .attempt(deviceID: id))
        }
    }

    func testPeriodicAttemptsBackOffFromFiveToThirtySeconds() {
        XCTAssertEqual((0...6).map(TunnelAutoReconnectPolicy.retryDelay(afterFailedAttempts:)), [5, 10, 20, 30, 30, 30, 30])
        XCTAssertEqual(TunnelAutoReconnectPolicy.retryDelay(afterFailedAttempts: 10_000), 30)
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(since: 0)), .wait(seconds: 5))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(since: 5)), .attempt(deviceID: id))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(since: 19, failures: 2)), .wait(seconds: 1))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(since: 29, failures: 9)), .wait(seconds: 1))
    }

    func testAFollowUpDueAttemptsAtOnceButNeverOverlapsOrIgnoresAStop() {
        var due = inputs(since: 0)
        due.followUpDue = true
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(due), .attempt(deviceID: id))
        due.tunnel = .starting
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(due), .busy)
        due.tunnel = .error("x")
        due.isStoppedByUser = true
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(due), .stop(.stoppedByUser))
    }

    func testThePhoneComingBackTriesAtOnceButNotInATightLoop() {
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(becameVisible: true, since: 2, failures: 5)),
                       .attempt(deviceID: id))
        XCTAssertEqual(TunnelAutoReconnectPolicy.evaluate(inputs(becameVisible: true, since: 0.5)), .wait(seconds: 1.5))
    }
}

@MainActor
final class TunnelAutoReconnectorTests: XCTestCase {
    private let udid = "00008130-0011223344556677"

    private func makeReconnector(
        _ tunnel: FakeReconnectTunnel,
        enabled: Bool = true
    ) -> (TunnelAutoReconnector, ControlledReconnectSleeper, ReconnectTestClock) {
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let reconnector = TunnelAutoReconnector(environment: TunnelAutoReconnectEnvironment(
            isEnabled: enabled, tunnel: tunnel, sleeper: sleeper, now: { clock.now }
        ))
        addTeardownBlock { @MainActor in reconnector.cancel() }
        return (reconnector, sleeper, clock)
    }

    private func waitUntil(
        _ what: String, timeout: TimeInterval = 5, _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline {
                XCTFail("Timed out waiting for: \(what)")
                throw BoundedWaitTimeout()
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    func testAHealthFailureReconnectsAsSoonAsThePhoneIsVisibleAgain() async throws {
        let tunnel = FakeReconnectTunnel()
        tunnel.automaticStartResult = .running
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        reconnector.noteVisibleDevices([])

        tunnel.state = .error("Health check failed")
        XCTAssertTrue(reconnector.isReconnecting, "the pill reads Reconnecting, not Error")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)

        clock.now += 3
        reconnector.noteVisibleDevices([udid])

        try await waitUntil("the reconnect") { tunnel.automaticStarts == [self.udid] }
        try await waitUntil("reconnected") { !reconnector.isReconnecting }
        XCTAssertEqual(tunnel.state, .running)
        await settle()
        XCTAssertEqual(tunnel.automaticStarts.count, 1)
    }

    /// Live 2026-11-03 04:00:25-30: the phone came back while an attempt was running; the
    /// next attempt waited instead of starting as soon as that one ended.
    func testThePhoneBecomingVisibleDuringAFailedAttemptRunsOneFollowUpAtOnce() async throws {
        let tunnel = FakeReconnectTunnel()
        let gate = ReconnectTestGate()
        tunnel.automaticStartGate = gate
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        reconnector.noteVisibleDevices([])
        tunnel.state = .error("Health check failed")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        clock.now += 5
        await sleeper.releaseOldest()
        try await waitUntil("attempt 1 in flight") { tunnel.automaticStarts.count == 1 }
        reconnector.noteVisibleDevices([udid])
        await gate.open()

        try await waitUntil("the follow-up") { tunnel.automaticStarts.count == 2 }
        try await waitUntil("the backoff after the follow-up") { await sleeper.recordedRequests().count == 2 }
        await settle()
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(requests, [5, TunnelAutoReconnectPolicy.retryDelay(afterFailedAttempts: 2)],
                       "no wait between the attempt and its follow-up; then the backoff")
        XCTAssertEqual(tunnel.automaticStarts.count, 2, "one follow-up only")
    }

    func testAnAttemptWithNothingNewDuringItKeepsTheBackoff() async throws {
        let tunnel = FakeReconnectTunnel()
        let gate = ReconnectTestGate()
        tunnel.automaticStartGate = gate
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        clock.now += 5
        await sleeper.releaseOldest()
        try await waitUntil("attempt 1 in flight") { tunnel.automaticStarts.count == 1 }
        await gate.open()

        try await waitUntil("the backoff wait") { await sleeper.recordedRequests().count == 2 }
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(requests, [5, 10])
        XCTAssertEqual(tunnel.automaticStarts.count, 1)
        _ = reconnector
    }

    func testAnAbsentPhoneIsRetriedWithBackoffNotInALoop() async throws {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")

        let expected: [TimeInterval] = [5, 10, 20, 30, 30]
        for (index, delay) in expected.enumerated() {
            try await waitUntil("wait \(index + 1)") { await sleeper.recordedRequests().count == index + 1 }
            XCTAssertEqual(tunnel.automaticStarts.count, index, "no attempt before the delay")
            clock.now += delay
            await sleeper.releaseOldest()
            if index < expected.count - 1 {
                try await waitUntil("attempt \(index + 1)") { tunnel.automaticStarts.count == index + 1 }
            }
        }
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(Array(requests.prefix(expected.count)), expected)
        XCTAssertTrue(reconnector.isReconnecting)
        XCTAssertEqual(Set(tunnel.automaticStarts), [udid], "the remembered UDID, whatever is selected")
    }

    func testStopTunnelEndsTheReconnect() async throws {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        tunnel.isStoppedByUser = true
        tunnel.state = .stopping
        tunnel.state = .idle

        try await waitUntil("stopped") { !reconnector.isReconnecting }
        clock.now += 60
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
    }

    func testAUserStopOfALiveTunnelNeverReconnects() async {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, _) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.isStoppedByUser = true
        tunnel.state = .stopping
        tunnel.state = .idle
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertFalse(reconnector.isReconnecting)
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(requests, [])
    }

    func testDisabledUnderTestHostsAndPreviews() async {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, _, _) = makeReconnector(tunnel, enabled: false)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertFalse(reconnector.isReconnecting)
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
    }

    func testAStartAlreadyInFlightIsNotOverlapped() async throws {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        tunnel.state = .starting // the user pressed Start
        clock.now += 60
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertTrue(tunnel.automaticStarts.isEmpty, "never a second Start beside the user's")
        XCTAssertTrue(reconnector.isReconnecting)

        tunnel.state = .error("not visible") // the user's Start failed: keep trying
        try await waitUntil("the next attempt") { tunnel.automaticStarts == [self.udid] }
    }

    func testAdoptingTheHelperConnectionEndsTheWait() async throws {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, _) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        tunnel.state = .idle
        tunnel.state = .starting
        tunnel.state = .running // the 5 s poll adopted the helper's connection

        XCTAssertFalse(reconnector.isReconnecting)
        try await waitUntil("the wait cancelled") { await sleeper.pendingCount() == 0 }
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
    }

    // Review 2026-11-03 issue 8: a Stop the state machine
    // ignores did not wake the loop, so "Reconnecting…" stayed up for the rest of the wait.

    func testAStopTheStateMachineIgnoresStillEndsReconnectingAtOnce() async throws {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        tunnel.state = .idle // a failed attempt can also end idle
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }
        XCTAssertTrue(reconnector.isReconnecting)

        tunnel.stopTunnel() // (.idle, .stopRequested) is ignored: no transition

        XCTAssertFalse(reconnector.isReconnecting)
        clock.now += 60
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
    }

    // Review 2026-11-03 issue 11: Quit's cancel() left the subscription armed; a health
    // failure during teardown re-armed it and relaunched the helper Quit had stopped.

    func testCancelShutsTheReconnectorDownForGood() async {
        let tunnel = FakeReconnectTunnel()
        let (reconnector, sleeper, _) = makeReconnector(tunnel)
        tunnel.state = .running

        reconnector.cancel() // Quit

        tunnel.state = .error("Health check failed")
        reconnector.noteVisibleDevices([udid])
        await settle()
        XCTAssertFalse(reconnector.isReconnecting)
        XCTAssertTrue(tunnel.automaticStarts.isEmpty)
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(requests, [])
    }

    // Review 2026-11-03 issue 2: the reconnector keeps the last attempt's error for the notice.

    func testTheLastAttemptsErrorIsKeptUntilTheReconnectEnds() async throws {
        let tunnel = FakeReconnectTunnel()
        tunnel.automaticStartError = "ConnectionTerminatedError: refused"
        let (reconnector, sleeper, clock) = makeReconnector(tunnel)
        tunnel.state = .running
        tunnel.state = .error("Health check failed")
        XCTAssertNil(reconnector.lastAttemptError, "no attempt yet: the loss is not an attempt's error")
        try await waitUntil("the periodic wait") { await sleeper.pendingCount() == 1 }

        clock.now += 5
        await sleeper.releaseOldest()
        try await waitUntil("the first attempt") { tunnel.automaticStarts.count == 1 }
        try await waitUntil("its error kept") { reconnector.lastAttemptError == "ConnectionTerminatedError: refused" }

        tunnel.automaticStartResult = .running
        tunnel.automaticStartError = nil
        clock.now += 3
        reconnector.noteVisibleDevices([udid])
        try await waitUntil("reconnected") { !reconnector.isReconnecting }
        XCTAssertNil(reconnector.lastAttemptError)
    }
}

/// Reconnect tunnel (the tunnel pill and Settings) never stops a live tunnel, and a second
/// click while one runs does nothing.
@MainActor
final class ReconnectTunnelTests: XCTestCase {
    private let deviceID = "00008130-0011223344556677"

    func testReconnectTunnelHandsTheTunnelToReconnectOnce() async throws {
        let tunnel = FakeReconnectTunnel()
        tunnel.state = .error("Health check failed")
        let gate = ReconnectTestGate()
        tunnel.reconnectGate = gate
        let deviceManager = QuietReconnectDeviceManager(startBackgroundServices: false)
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: FakeLocationInjector(),
            managedLocationSessionSource: EmptyManagedSessionSource(),
            deviceManager: deviceManager,
            tunnelQuitController: RecordingTunnelQuitController(),
            tunnelAutoReconnect: TunnelAutoReconnectEnvironment(
                isEnabled: true, tunnel: tunnel, sleeper: ControlledReconnectSleeper(),
                now: { Date(timeIntervalSinceReferenceDate: 0) }
            )
        )
        let phone = Device(id: deviceID, displayName: "Owner iPhone", connectionType: .wifi,
                           productType: "iPhone17,1", productVersion: "27.2", deviceName: "Owner iPhone")
        state.device.availableDevices = [phone]
        state.device.selectedDevice = phone
        XCTAssertFalse(state.isReconnectingTunnel)

        let first = Task { await state.reconnectTunnel() }
        var deadline = Date().addingTimeInterval(5)
        while tunnel.reconnectCalls.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(tunnel.reconnectCalls, [deviceID], "Reconnect goes through the no-stop path")
        XCTAssertTrue(state.isReconnectingTunnel, "a Reconnect tunnel is in flight")

        let second = Task { await state.reconnectTunnel() }
        deadline = Date().addingTimeInterval(0.05)
        while Date() < deadline { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(tunnel.reconnectCalls.count, 1, "an extra click does nothing")

        await gate.open()
        await first.value
        await second.value
        XCTAssertFalse(state.isReconnectingTunnel)
        XCTAssertEqual(tunnel.reconnectCalls.count, 1)
    }
}
