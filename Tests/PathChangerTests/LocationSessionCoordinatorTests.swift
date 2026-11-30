import XCTest
@testable import PathChanger

@MainActor
final class LocationSessionCoordinatorTests: XCTestCase {

  var coordinator: LocationSessionCoordinator!
  fileprivate var fakeInjector: FakeLocationInjector!

  // MARK: - Persistent-Bridge Error Mapping on Reject

  func test_reject_withLocalNetworkBlocked_marksConnectionFailed() throws {
    // macOS refusing the helper's mDNS queries leaves it unable to reach the phone over
    // Wi-Fi: connection loss, never "applied" or a one-off application failure.
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(LocationCoordinate(latitude: 36.30, longitude: -86.62), mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(
      requestID: request.id,
      error: PersistentLocationBridge.PersistentBridgeError.localNetworkBlocked("lanes failed")
    )

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed while macOS blocks the local network")
    }
    guard case .uncertain = coordinator.state.application else {
      return XCTFail("Expected application .uncertain while macOS blocks the local network")
    }
  }

  func test_reject_withTransportSwitchCloseUnconfirmed_marksConnectionFailedAndKeepsReceipt() throws {
    // P0-2: the helper could not confirm the old connection closed when the transport
    // changed. The old connection may still hold the location: connection loss with the
    // last receipt kept as uncertain, never a one-off failure or a cleared location.
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .usb,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(LocationCoordinate(latitude: 36.30, longitude: -86.62), mode: .teleport)
    let first = try coordinator.beginApplication()
    XCTAssertNil(coordinator.accept(LocationInjectionReceipt(
      requestID: first.id,
      session: UUID(),
      coordinate: LocationCoordinate(latitude: 36.30, longitude: -86.62),
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )))
    coordinator.select(LocationCoordinate(latitude: 36.40, longitude: -86.70), mode: .teleport)
    let second = try coordinator.beginApplication()

    _ = coordinator.reject(
      requestID: second.id,
      error: PersistentLocationBridge.PersistentBridgeError.transportSwitchCloseUnconfirmed("close failed")
    )

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed after an unconfirmed transport-switch close")
    }
    guard case .uncertain(let lastReceipt, _) = coordinator.state.application else {
      return XCTFail("Expected application .uncertain, got \(coordinator.state.application)")
    }
    XCTAssertEqual(lastReceipt?.coordinate, LocationCoordinate(latitude: 36.30, longitude: -86.62))
  }

  func test_reject_withDeviceNotVisible_marksConnectionFailed() throws {
    // A Move after an idle Wi-Fi drop reconnects first; the helper then reports the
    // phone as not visible. That is connection loss, never a one-off application
    // failure over a "connected" connection (review 2026-11-01).
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(LocationCoordinate(latitude: 36.30, longitude: -86.62), mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(
      requestID: request.id,
      error: PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(
        "DeviceLanesUnavailable: DVT lanes unavailable (userspace tunnel: DeviceNotFoundError: gone)"
      )
    )

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed when the phone is not visible")
    }
    guard case .uncertain = coordinator.state.application else {
      return XCTFail("Expected application .uncertain when the phone is not visible")
    }
  }

  func test_reject_withPersistentBridgeConnectionLossText_marksConnectionFailed() throws {
    // The default five-mode path surfaces provider failures as PersistentBridgeError
    // with raw provider text; the coordinator must recognize the connection-loss
    // signatures in that text instead of treating them as generic failures
    // (the false-connected defect from the 2026-10-24 live incident).
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(
      requestID: request.id,
      error: PersistentLocationBridge.PersistentBridgeError.bridgeError("OSError: [Errno 65] No route to host")
    )

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed for persistent-bridge connection loss")
    }
    guard case .uncertain = coordinator.state.application else {
      return XCTFail("Expected application .uncertain for persistent-bridge connection loss")
    }
  }

  func test_reject_withPersistentBridgeGenericError_keepsConnectionReady() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(
      requestID: request.id,
      error: PersistentLocationBridge.PersistentBridgeError.bridgeError("some unrelated provider error")
    )

    XCTAssertEqual(coordinator.state.connection, .ready(identity: identity))
    guard case .failed = coordinator.state.application else {
      return XCTFail("Expected application .failed for generic bridge rejection")
    }
  }
  
  // MARK: - P0-4 post-acknowledgement semantics

  private func seedHeldReceipt(_ coordinate: LocationCoordinate) throws -> LocationSessionIdentity {
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()
    XCTAssertNil(coordinator.accept(LocationInjectionReceipt(
      requestID: request.id, session: UUID(), coordinate: coordinate, transport: .wifi,
      endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
    )))
    return identity
  }

  /// What AppState does with each bridge event (`handleLocationBridgeEvent`).
  private func replayBridgeEvents(_ events: [LocationBridgeEvent]) {
    for event in events {
      switch event {
      case .receipt(let receipt): _ = coordinator.accept(receipt)
      case .sessionLost(_, let reason): coordinator.connectionLost(reason: reason)
      default: XCTFail("unexpected event \(event)")
      }
    }
  }

  func test_queuedPointAcknowledgedThenLost_isUncertainWithTheNewPoint() throws {
    _ = try seedHeldReceipt(LocationCoordinate(latitude: 36.30, longitude: -86.62))
    let second = LocationCoordinate(latitude: 36.40, longitude: -86.70)
    coordinator.select(second, mode: .joystick)
    let request = try coordinator.beginApplication()
    replayBridgeEvents([
      .receipt(LocationInjectionReceipt(
        requestID: request.id, session: UUID(), coordinate: second, transport: .wifi,
        endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
      )),
      .sessionLost(nil, reason: "record refresh failed"),
    ])
    guard case .uncertain(let lastReceipt, _) = coordinator.state.application else {
      return XCTFail("a kept queued point then a loss must read uncertain, got \(coordinator.state.application)")
    }
    XCTAssertEqual(lastReceipt?.coordinate, second, "the newest acknowledged point is what the phone may hold")
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.requestID, request.id)
  }

  func test_queuedMismatchedAcknowledgementLoss_isUncertainNeverFailedOrStuckApplying() throws {
    let first = LocationCoordinate(latitude: 36.30, longitude: -86.62)
    _ = try seedHeldReceipt(first)
    coordinator.select(LocationCoordinate(latitude: 36.40, longitude: -86.70), mode: .joystick)
    _ = try coordinator.beginApplication()
    replayBridgeEvents([.sessionLost(nil, reason: "record refresh failed")])
    guard case .uncertain(let lastReceipt, _) = coordinator.state.application else {
      return XCTFail("a mismatched acknowledgement must read uncertain, got \(coordinator.state.application)")
    }
    XCTAssertEqual(lastReceipt?.coordinate, first, "nothing newer was confirmed")
    // Nothing is left Applying: a new Move after the reconnect begins normally.
    coordinator.connectionReady(LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 2
    ))
    coordinator.select(LocationCoordinate(latitude: 36.50, longitude: -86.80), mode: .joystick)
    XCTAssertNoThrow(try coordinator.beginApplication(), "the lost queued point must not wedge Move")
  }

  func test_reject_applyAcknowledgedThenRefreshThrows_keepsTheNewReceiptAndIsUncertain() throws {
    _ = try seedHeldReceipt(LocationCoordinate(latitude: 36.30, longitude: -86.62))
    let second = LocationCoordinate(latitude: 36.40, longitude: -86.70)
    coordinator.select(second, mode: .teleport)
    let request = try coordinator.beginApplication()
    let acknowledged = LocationInjectionReceipt(
      requestID: request.id, session: UUID(), coordinate: second, transport: .wifi,
      endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied
    )

    _ = coordinator.reject(
      requestID: request.id,
      error: LocationInjectionError.appliedButUnconfirmed(acknowledged, "record refresh failed")
    )

    guard case .uncertain(let lastReceipt, _) = coordinator.state.application else {
      return XCTFail("an acknowledged apply must read uncertain, got \(coordinator.state.application)")
    }
    XCTAssertEqual(lastReceipt?.coordinate, second, "the acknowledged location is what the phone may hold")
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt?.requestID, request.id,
                   "the acknowledgement was dropped")
    guard case .failed = coordinator.state.connection else {
      return XCTFail("the connection reconciles (fails, then recovers), got \(coordinator.state.connection)")
    }
  }

  func test_clear_acknowledgedThenConfirmThrows_isUncertainWithNothingHeldAndARetryReachesTheInjector() async throws {
    _ = try seedHeldReceipt(LocationCoordinate(latitude: 36.30, longitude: -86.62))
    await fakeInjector.setClearError(LocationInjectionError.clearedButUnconfirmed("record still lists it"))

    let error = await coordinator.clear()

    XCTAssertEqual(error, .clearUnconfirmed)
    guard case .uncertain(let lastReceipt, _) = coordinator.state.application else {
      return XCTFail("an acknowledged Clear must read uncertain, got \(coordinator.state.application)")
    }
    XCTAssertNil(lastReceipt, "an acknowledged Clear must not keep claiming the old location")
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
    XCTAssertNil(coordinator.state.desiredLocation, "nothing is reapplied after an acknowledged Clear")

    await fakeInjector.setClearError(nil)
    let retry = await coordinator.clear()
    XCTAssertNil(retry, "a retried Clear is never wedged")
    guard case .idle = coordinator.state.application else {
      return XCTFail("a confirmed retry ends idle, got \(coordinator.state.application)")
    }
    let clears = await fakeInjector.calls().filter { if case .clear = $0 { return true }; return false }.count
    XCTAssertEqual(clears, 2, "the retry reached the injector")
  }

  override func setUp() {
    super.setUp()
    fakeInjector = FakeLocationInjector()
    coordinator = LocationSessionCoordinator(injector: fakeInjector)
  }

  // MARK: - Connection Failure Epoch

  func test_everyConnectionFailureAdvancesTheFailureEpoch_evenWithTheSameReason() async {
    // A caller that awaits (the post-Clear probe) tells a newer failure from the one it
    // started with by this epoch: an identical reason string cannot (review 2026-11-01).
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .direct, generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(LocationCoordinate(latitude: 37.7749, longitude: -122.4194), mode: .teleport)
    let start = coordinator.connectionFailureEpoch

    coordinator.connectionLost(reason: "Health check failed")
    XCTAssertEqual(coordinator.connectionFailureEpoch, start &+ 1)
    coordinator.connectionLost(reason: "Health check failed")
    XCTAssertEqual(coordinator.connectionFailureEpoch, start &+ 2)

    let exhausted = await coordinator.recover(strategy: ReconnectionStrategy(
      maxAttempts: 0, initialDelaySeconds: 0, maxDelaySeconds: 0, backoffMultiplier: 1, jitterFactor: 0
    )) { _, previous in
      XCTFail("no attempt with maxAttempts 0")
      return previous!
    }
    XCTAssertEqual(exhausted, .recoveryExhausted)
    XCTAssertEqual(coordinator.connectionFailureEpoch, start &+ 3, "a failed recovery is a connection failure too")

    coordinator.connectionReady(identity)
    XCTAssertEqual(coordinator.connectionFailureEpoch, start &+ 3, "Ready does not advance it")
  }
  
  // MARK: - Connection-Loss Propagation on Reject

  func test_reject_withEndpointUnreachable_marksConnectionFailedAndApplicationUncertain() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(requestID: request.id, error: LocationInjectionError.endpointUnreachable)

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed after connection-loss rejection")
    }
    guard case .uncertain(let receipt, _) = coordinator.state.application else {
      return XCTFail("Expected application .uncertain after connection-loss rejection")
    }
    XCTAssertNil(receipt)
  }

  func test_reject_withDeviceNotFound_marksConnectionFailedAndApplicationUncertain() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(requestID: request.id, error: LocationInjectionError.deviceNotFound)

    guard case .failed = coordinator.state.connection else {
      return XCTFail("Expected connection .failed after deviceNotFound rejection")
    }
    guard case .uncertain = coordinator.state.application else {
      return XCTFail("Expected application .uncertain after deviceNotFound rejection")
    }
  }

  func test_reject_withGenericError_keepsConnectionReadyAndApplicationFailed() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()

    _ = coordinator.reject(requestID: request.id, error: LocationInjectionError.injectionFailed("boom"))

    XCTAssertEqual(coordinator.state.connection, .ready(identity: identity))
    guard case .failed = coordinator.state.application else {
      return XCTFail("Expected application .failed for generic rejection")
    }
  }

  // MARK: - State Initialization

  func test_initialState_isIdle() {
    XCTAssertEqual(coordinator.state.application, .idle)
    XCTAssertEqual(coordinator.state.movement, .idle)
    XCTAssertNil(coordinator.state.desiredLocation)
  }
  
  // MARK: - Select Target and Mode
  
  func test_select_withTeleportMode_setsDesiredTargetAndMode() {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    
    coordinator.select(coordinate, mode: .teleport)
    
    XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
    XCTAssertEqual(coordinator.state.application, .idle)
  }
  
  // MARK: - Begin Application After Connection
  
  func test_beginApplication_beforeConnectionReady_throwsNoReadySession() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    XCTAssertThrowsError(try coordinator.beginApplication()) { error in
      XCTAssertEqual(error as? LocationSessionTransitionError, .noReadySession)
    }
  }
  
  func test_beginApplication_withReadySessionButNoDesiredLocation_throwsNoDesiredLocation() throws {
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    XCTAssertThrowsError(try coordinator.beginApplication()) { error in
      XCTAssertEqual(error as? LocationSessionTransitionError, .noDesiredLocation)
    }
  }
  
  func test_beginApplication_afterConnectionReady_returnsRequestWithSelectedTarget() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    
    XCTAssertEqual(request.coordinate, coordinate)
    XCTAssertEqual(request.mode, .teleport)
  }
  
  func test_beginApplication_setsApplicationToApplying() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    
    guard case .applying(let requestID, let targetCoord) = coordinator.state.application else {
      XCTFail("Expected .applying state after beginApplication")
      return
    }
    
    XCTAssertEqual(requestID, request.id)
    XCTAssertEqual(targetCoord, coordinate)
  }
  
  func test_beginApplication_throwsBeginApplicationDuringClearing() async throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    _ = coordinator.accept(receipt)
    
    await fakeInjector.setShouldBlockClear(true)
    let clearTask = Task {
      return await coordinator.clear()
    }
    
    // Wait for clear to enter blocking state
    try await fakeInjector.waitForClearEntered()
    
    XCTAssertThrowsError(try coordinator.beginApplication()) { error in
      XCTAssertEqual(error as? LocationSessionTransitionError, .beginApplicationDuringClearing)
    }
    
    await fakeInjector.releaseClear()
    _ = await clearTask.value
  }
  
  // MARK: - Accept Receipt
  
  func test_accept_afterBeginApplication_activatesApplicationState() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    
    let error = coordinator.accept(receipt)
    
    XCTAssertNil(error)
    guard case .active = coordinator.state.application else {
      XCTFail("Expected .active state after accept")
      return
    }
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
  }
  
  func test_accept_withRequestMismatch_returnsError() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: UUID(),
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error for request mismatch")
      return
    }
    guard case .requestMismatch = error else {
      XCTFail("Expected .requestMismatch error, got \(error)")
      return
    }
  }
  
  func test_accept_withCoordinateMismatch_returnsCoordinateMismatchError() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let differentCoord = LocationCoordinate(latitude: 40.7128, longitude: -74.0060)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: differentCoord,
      completedAt: Date(),
      outcome: .applied
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error for coordinate mismatch")
      return
    }
    guard case .coordinateMismatch = error else {
      XCTFail("Expected .coordinateMismatch error, got \(error)")
      return
    }
  }
  
  func test_accept_withQueuedOutcome_doesNotActivate() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .queued
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error for queued outcome")
      return
    }
    guard case .receiptNotApplied = error else {
      XCTFail("Expected .receiptNotApplied error, got \(error)")
      return
    }
    
    // Verify application remains in applying state
    guard case .applying = coordinator.state.application else {
      XCTFail("Expected .applying state to remain after queued receipt")
      return
    }
    
    // Verify pending request is not consumed
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
  }
  
  func test_accept_withFailedOutcome_doesNotActivate() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .failed(code: "Device error")
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error for failed outcome")
      return
    }
    guard case .applicationFailed = error else {
      XCTFail("Expected .applicationFailed error, got \(error)")
      return
    }
    
    // Verify application is set to failed
    guard case .failed = coordinator.state.application else {
      XCTFail("Expected .failed state after failed receipt")
      return
    }
    
    // Verify pending request is consumed
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
  }
  
  func test_accept_withoutPendingRequest_returnsNoPendingRequest() {
    let receipt = LocationInjectionReceipt(
      requestID: UUID(),
      session: UUID(),
      coordinate: LocationCoordinate(latitude: 37.7749, longitude: -122.4194),
      completedAt: Date(),
      outcome: .applied
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error when no pending request")
      return
    }
    guard case .noPendingRequest = error else {
      XCTFail("Expected .noPendingRequest error, got \(error)")
      return
    }
  }
  
  // MARK: - Connection Lost
  
  func test_connectionLost_nilsPendingRequest() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    
    coordinator.connectionLost(reason: "Device disconnected")
    
    // Try to accept after connection lost
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    
    let error = coordinator.accept(receipt)
    guard let error = error else {
      XCTFail("Expected error when pending request is nil after connection lost")
      return
    }
    guard case .noPendingRequest = error else {
      XCTFail("Expected .noPendingRequest error, got \(error)")
      return
    }
  }
  
  // MARK: - Clear and Reentrancy
  
  func test_clear_success_clearsState() async throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    _ = coordinator.accept(receipt)
    
    let error = await coordinator.clear()
    
    XCTAssertNil(error)
    XCTAssertNil(coordinator.state.desiredLocation)
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
    guard case .idle = coordinator.state.application else {
      XCTFail("Expected .idle state after successful clear")
      return
    }
  }
  
  func test_clear_failure_retainsState() async throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    _ = coordinator.accept(receipt)
    
    await fakeInjector.setShouldFailClear(true)
    
    let error = await coordinator.clear()
    
    guard let error = error as? LocationSessionTransitionError else {
      XCTFail("Expected LocationSessionTransitionError")
      return
    }
    guard case .clearFailed = error else {
      XCTFail("Expected .clearFailed error")
      return
    }
    
    guard case .failed = coordinator.state.application else {
      XCTFail("Expected .failed state after clear failure")
      return
    }
    
    XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
  }
  
  func test_clear_withConnectionLossDuringAConfirmedClear_succeedsAndKeepsConnectionFailed() async throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    _ = coordinator.accept(receipt)
    
    await fakeInjector.setShouldBlockClear(true)
    
    let clearTask = Task {
      return await coordinator.clear()
    }
    
    // Wait for clear to enter blocking state
    try await fakeInjector.waitForClearEntered()
    
    // Simulate connection loss while clearing
    coordinator.connectionLost(reason: "Device disconnected during clear")
    
    // The Clear owns the location dimension until it returns; the loss reports the
    // connection only. A loss that moved the phase off `.clearing` mid-await turned a
    // confirmed Clear into a wedge (live 2026-11-01) and let beginApplication past the
    // coordinator's own Clear guard.
    XCTAssertEqual(coordinator.state.application, .clearing)
    XCTAssertEqual(coordinator.state.connection, .failed("Device disconnected during clear"))
    XCTAssertThrowsError(try coordinator.beginApplication()) { error in
      XCTAssertEqual(error as? LocationSessionTransitionError, .beginApplicationDuringClearing)
    }
    
    await fakeInjector.releaseClear()
    
    let clearError = await clearTask.value
    
    // The injector confirmed the Clear: the device holds no simulated location, so
    // Clear succeeded even though the connection was lost during the await
    // (live 2026-11-01: reporting it failed wedged Move and offered to preserve a
    // location that no longer existed).
    XCTAssertNil(clearError)
    XCTAssertEqual(coordinator.state.application, .idle)
    XCTAssertNil(coordinator.state.desiredLocation)
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
    XCTAssertNil(coordinator.state.heldWhileApplying)
    // The connection dimension stays as the loss left it.
    XCTAssertEqual(coordinator.state.connection, .failed("Device disconnected during clear"))
    XCTAssertThrowsError(try coordinator.beginApplication())
  }
  
  func testAcceptAdoptsAReceiptFromANewerBridgeSession() throws {
    // The bridge starts a new session generation after a Clear (old acknowledgements
    // must not reactivate). The receipt for the exact pending request on that newer
    // session proves the location applied; rejecting it as stale left Teleport after
    // Clear, and every moving mode, unacknowledged while the device held it
    // (live 2026-11-01).
    let coordinate = LocationCoordinate(latitude: 36.30430, longitude: -86.64136)
    coordinator.select(coordinate, mode: .teleport)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .unresolved, generation: 1
    )
    coordinator.connectionReady(identity)
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id, session: UUID(), coordinate: coordinate,
      transport: .wifi, endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 2, completedAt: Date(), outcome: .applied
    )

    XCTAssertNil(coordinator.accept(receipt))
    XCTAssertTrue(coordinator.state.application.isActive)
    XCTAssertEqual(coordinator.state.connection, .ready(identity: LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 2
    )))

    // The next application on that session is bound to the adopted generation.
    coordinator.select(coordinate, mode: .teleport)
    let next = try coordinator.beginApplication()
    let older = LocationInjectionReceipt(
      requestID: next.id, session: UUID(), coordinate: coordinate,
      transport: .wifi, endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 1, completedAt: Date(), outcome: .applied
    )
    XCTAssertEqual(coordinator.accept(older), .staleGeneration)
  }

  func testAcceptRejectsReceiptFromStaleGeneration() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    coordinator.select(coordinate, mode: .teleport)
    
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .wifi,
      endpointClass: .direct,
      generation: 1
    )
    coordinator.connectionReady(identity)
    
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      sessionGeneration: identity.generation,
      completedAt: Date(),
      outcome: .applied
    )
    
    coordinator.connectionReady(LocationSessionIdentity(
      stableDeviceID: identity.stableDeviceID,
      transport: identity.transport,
      endpointClass: identity.endpointClass,
      generation: 2
    ))

    let error = coordinator.accept(receipt)
    XCTAssertEqual(error, .staleGeneration)
    XCTAssertFalse(coordinator.state.application.isActive)
  }


  func test_cancelPendingApplication_restoresLastAcknowledgedReceipt() throws {
    let coordinate = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    let identity = LocationSessionIdentity(stableDeviceID: "device-123", transport: .usb, endpointClass: .direct, generation: 1)
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .joystick)
    let first = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(requestID: first.id, session: UUID(), coordinate: coordinate, transport: .usb, endpointClass: .direct, sessionGeneration: 1, completedAt: Date(), outcome: .applied)
    XCTAssertNil(coordinator.accept(receipt))
    coordinator.select(LocationCoordinate(latitude: 38, longitude: -123), mode: .joystick)
    let pending = try coordinator.beginApplication()
    XCTAssertNil(coordinator.cancelPendingApplication(requestID: pending.id))
    XCTAssertEqual(coordinator.state.application, .active(receipt: receipt))
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
  }

  func testAcceptPromotesUnresolvedEndpointFromAppliedProviderReceipt() throws {
    let coordinate = LocationCoordinate(latitude: 37.33182, longitude: -122.03118)
    let provisional = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .usb,
      endpointClass: .unresolved,
      generation: 7
    )
    coordinator.connectionReady(provisional)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: .usb,
      actualChannel: .nativeRSD,
      endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 7,
      completedAt: Date(),
      outcome: .applied
    )

    XCTAssertNil(coordinator.accept(receipt))
    XCTAssertEqual(
      coordinator.state.connection,
      .ready(identity: LocationSessionIdentity(
        stableDeviceID: provisional.stableDeviceID,
        transport: provisional.transport,
        endpointClass: receipt.endpointClass,
        generation: provisional.generation
      ))
    )
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
  }

  func testAcceptRejectsEndpointReplacementAfterProviderTruthResolved() throws {
    let coordinate = LocationCoordinate(latitude: 37.33182, longitude: -122.03118)
    let resolved = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .usb,
      endpointClass: .direct,
      generation: 8
    )
    coordinator.connectionReady(resolved)
    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()
    let receipt = LocationInjectionReceipt(
      requestID: request.id,
      session: UUID(),
      coordinate: coordinate,
      transport: .usb,
      actualChannel: .nativeRSD,
      endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 8,
      completedAt: Date(),
      outcome: .applied
    )

    XCTAssertEqual(coordinator.accept(receipt), .requestMismatch)
    XCTAssertEqual(coordinator.state.connection, .ready(identity: resolved))
    XCTAssertNil(coordinator.state.lastAcknowledgedReceipt)
  }

  func testAdoptHeldSessionRestoresAcknowledgedTruthWithoutMovement() {
    let coordinate = LocationCoordinate(latitude: 37.33182, longitude: -122.03118)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123",
      transport: .usb,
      endpointClass: .remoteServiceDiscovery,
      generation: 9
    )
    let receipt = LocationInjectionReceipt(
      requestID: UUID(),
      session: UUID(),
      coordinate: coordinate,
      transport: .usb,
      actualChannel: .explicitRSD,
      endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 9,
      completedAt: Date(),
      outcome: .applied
    )

    let error = coordinator.adoptHeldSession(identity: identity, receipt: receipt)

    XCTAssertNil(error)
    XCTAssertEqual(coordinator.state.connection, .ready(identity: identity))
    XCTAssertEqual(coordinator.state.application, .active(receipt: receipt))
    XCTAssertEqual(coordinator.state.lastAcknowledgedReceipt, receipt)
    XCTAssertEqual(coordinator.state.desiredLocation, coordinate)
    XCTAssertEqual(coordinator.state.movement, .idle)
  }

  func testARestoredSessionAcceptsTheHelperReopeningOnAnotherLane() throws {
    // The helper picks its lane: after a relaunch-restored userspace-RSD session drops,
    // it may reopen over usbmux direct. Pinning the restored class rejected every later
    // hop as requestMismatch (review 2026-11-01).
    let coordinate = LocationCoordinate(latitude: 36.30430, longitude: -86.64136)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 9
    )
    let restored = LocationInjectionReceipt(
      requestID: UUID(), session: UUID(), coordinate: coordinate, transport: .wifi,
      actualChannel: .userspaceRSD, endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 9, completedAt: Date(), outcome: .applied
    )
    XCTAssertNil(coordinator.adoptHeldSession(identity: identity, receipt: restored))

    coordinator.select(coordinate, mode: .teleport)
    let request = try coordinator.beginApplication()
    let overDirect = LocationInjectionReceipt(
      requestID: request.id, session: UUID(), coordinate: coordinate, transport: .wifi,
      actualChannel: .usbmuxDirect, endpointClass: .direct,
      sessionGeneration: 9, completedAt: Date(), outcome: .applied
    )
    XCTAssertNil(coordinator.accept(overDirect))
    XCTAssertTrue(coordinator.state.application.isActive)
  }

  func testOnlyAnApplicationThatFollowsAnActiveLocationCarriesItAsHeld() throws {
    // The GUI shows the previous location as held during a movement step only when it
    // was active when the step began. After a failed step the helper has closed the
    // connection (the location ended), so the retry holds nothing (review 2026-11-01).
    let coordinate = LocationCoordinate(latitude: 36.30430, longitude: -86.64136)
    let identity = LocationSessionIdentity(
      stableDeviceID: "device-123", transport: .wifi, endpointClass: .unresolved, generation: 1
    )
    coordinator.connectionReady(identity)
    coordinator.select(coordinate, mode: .multiSpot)
    let first = try coordinator.beginApplication()
    XCTAssertNil(coordinator.state.heldWhileApplying, "nothing is held before the first receipt")
    let receipt = LocationInjectionReceipt(
      requestID: first.id, session: UUID(), coordinate: coordinate, transport: .wifi,
      actualChannel: .userspaceRSD, endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 1, completedAt: Date(), outcome: .applied
    )
    XCTAssertNil(coordinator.accept(receipt))

    let step = try coordinator.beginApplication()
    XCTAssertEqual(coordinator.state.heldWhileApplying, receipt)

    _ = coordinator.reject(requestID: step.id, error: LocationInjectionError.injectionFailed("DVT closed"))
    let retry = try coordinator.beginApplication()
    XCTAssertNil(coordinator.state.heldWhileApplying, "a retry after a failure holds nothing")

    // Stopping that retry before it was sent must not resurrect the ended location.
    XCTAssertNil(coordinator.cancelPendingApplication(requestID: retry.id))
    guard case .failed = coordinator.state.application else {
      return XCTFail("a cancelled retry restores Failed, got \(coordinator.state.application)")
    }

    // A cancelled step over an active location restores that location.
    coordinator.select(coordinate, mode: .multiSpot)
    let fresh = try coordinator.beginApplication()
    XCTAssertNil(coordinator.accept(LocationInjectionReceipt(
      requestID: fresh.id, session: UUID(), coordinate: coordinate, transport: .wifi,
      actualChannel: .userspaceRSD, endpointClass: .remoteServiceDiscovery,
      sessionGeneration: 1, completedAt: Date(), outcome: .applied
    )))
    let cancelled = try coordinator.beginApplication()
    XCTAssertNil(coordinator.cancelPendingApplication(requestID: cancelled.id))
    XCTAssertTrue(coordinator.state.application.isActive)
  }
}
