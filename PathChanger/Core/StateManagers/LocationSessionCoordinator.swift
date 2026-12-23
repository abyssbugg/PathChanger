import Foundation
import Combine

/// Typed errors for location session transitions.
enum LocationSessionTransitionError: Error, Equatable {
  case noDesiredLocation
  case noReadySession
  case noSelectedMode
  case noPendingRequest
  case requestMismatch
  case staleGeneration
  case clearUnavailable
  case clearFailed
  /// P0-4: the provider acknowledged the Clear but it could not be confirmed durably:
  /// the location is uncertain with nothing held; a retry reaches the helper again.
  case clearUnconfirmed
  /// The injector refused the Clear before sending anything: it holds no session for
  /// the identity. The application phase stays `.clearing` for the caller to commit.
  case noHeldSession
  case beginApplicationDuringClearing
  /// Another application request is already in flight (`pendingRequest != nil`) and the
  /// caller did not explicitly opt in to superseding it (BL-023).
  case applicationAlreadyInProgress
  case receiptNotApplied
  case applicationFailed
  case coordinateMismatch
  case recoveryExhausted
  case recoveryCancelled
  /// A transport change could not confirm the old helper connection closed (P0-2): the
  /// burst ends at once, with no further attempt over either transport.
  case transportCloseUnconfirmed
  /// A managed runtime rebuild began mid-burst: end immediately without spending retries
  /// or recovery budget so automatic reconnect can wait for the rebuild to finish.
  case runtimeChanging
  case stableDeviceMismatch
  /// A receipt or rejection arrived while a Clear owns the location dimension.
  /// Refused without mutating state: the Clear's outcome decides the phase.
  case clearingInProgress
}

enum LocationSessionLossEvent: Equatable, Sendable {
  case bridgeTerminated(exitCode: Int32)
  case tunnelHealthLost
  case tunnelStoppedByUser
  case selectedDeviceLost(stableDeviceID: String)
  case endpointReplaced
  case appCancelled

  var reason: String {
    switch self {
    case .bridgeTerminated(let exitCode): return "Location bridge terminated (exit \(exitCode))"
    case .tunnelHealthLost: return "Tunnel health lost"
    case .tunnelStoppedByUser: return "Tunnel stopped"
    case .selectedDeviceLost: return "Selected device lost"
    case .endpointReplaced: return "Location endpoint replaced"
    case .appCancelled: return "Application cancelled recovery"
    }
  }

  /// A loss the user caused (Stop Tunnel, Reconnect, transport switch, app cancel) is
  /// not repaired behind their back: automatic recovery would re-apply the location
  /// through the helper and undo the Stop.
  var startsAutomaticRecovery: Bool {
    switch self {
    case .tunnelStoppedByUser, .appCancelled:
      return false
    case .bridgeTerminated, .tunnelHealthLost, .selectedDeviceLost, .endpointReplaced:
      return true
    }
  }
}

/// Main actor-safe location session coordinator.
/// Manages the state machine for location injection via a LocationInjecting adapter.
/// State is the sole source of truth.
@MainActor
final class LocationSessionCoordinator: ObservableObject {
  @Published private(set) var state: LocationSessionState = LocationSessionState()
  /// A transport change could not confirm the old helper connection closed (P0-2), so
  /// that connection may still hold the last location. Ends only with device truth: a
  /// new applied receipt, a helper-confirmed restore, a confirmed Clear or a user Stop
  /// (`setApplicationPhase` to `.active` or `.idle`). The GUI never reads Ready meanwhile.
  @Published private(set) var previousConnectionMayHoldLocation = false
  /// Advances on every connection failure (a loss or a failed recovery), even one with
  /// the same reason text, so a caller that awaited can tell a newer failure from the one
  /// it started with.
  private(set) var connectionFailureEpoch: UInt64 = 0

  private let injector: any LocationInjecting

  // Implementation context (private)
  private var selectedMode: LocationMode?
  private var currentReadySession: LocationSessionIdentity?
  /// The session the latest `clear` tried to clear (its target, or the ready session it
  /// read at the start), nil when it had none. A caller that captured no session (the
  /// connection had failed) reads it to commit a `noHeldSession` outcome: a provisional
  /// Ready can be published between the caller's capture and the call (review
  /// 2026-11-02-163337 issue 1).
  private(set) var lastClearTarget: LocationSessionIdentity?
  private var previousSession: LocationSessionIdentity?
  private var pendingRequest: LocationApplicationRequest? { didSet { if pendingRequest == nil { pendingRequestIsQueued = false } } }
  fileprivate var pendingRequestIsQueued = false
  /// The application phase when the current run of `.applying` began; a cancelled
  /// application restores it.
  private var phaseBeforeApplying: LocationApplicationPhase?

  /// Location-state generation. Bumped by every transition that supersedes an
  /// in-flight `recover` burst (Clear, Stop's `locationEndedByStop`, a fresh apply or
  /// receipt, a newer ready session, a loss, an adopted held session). The burst
  /// captures it and drops completions that land after a newer generation — a
  /// cancelled recovery must not overwrite `.clearing`, `.idle`, a fresh `.ready` or
  /// a new `.applying` with `.failed`/`.uncertain`.
  private var locationEpoch: UInt64 = 0
  /// Serial identifying the burst that published the current `.reconnecting`, so a
  /// stale finish can repair only its own leftover without touching a newer burst's.
  private var recoverySerial: UInt64 = 0
  private var reconnectingRecoveryID: UInt64?

  init(injector: any LocationInjecting) {
    self.injector = injector
  }

  /// The only writer of the application phase: leaving `.applying` for any other
  /// phase ends "held while applying" — the receipt it described is no longer in
  /// flight, so a stale copy must not reach SystemDiagnostics or a later Clear.
  private func setApplicationPhase(_ phase: LocationApplicationPhase) {
    state.application = phase
    switch phase {
    case .active, .idle: previousConnectionMayHoldLocation = false
    case .applying, .uncertain, .lost, .clearing, .failed: break
    }
    if case .applying = phase {} else {
      state.heldWhileApplying = nil
    }
  }

  /// The stable device of the session the last loss ended (the one `recover` reconnects).
  var recoverableDeviceID: String? { (previousSession ?? currentReadySession)?.stableDeviceID }
  func events() async -> AsyncStream<LocationBridgeEvent> { await injector.events() }

  // MARK: - Public API

  /// Select a target coordinate and desired mode (app inactive).
  func select(_ coordinate: LocationCoordinate, mode: LocationMode) {
    replaceDesiredLocation(coordinate)
    self.selectedMode = mode
  }

  func beginApplication(supersedingPending: Bool = false) throws -> LocationApplicationRequest {
    try beginApplication(advancingEpoch: true, supersedingPending: supersedingPending)
  }

  private func beginApplication(advancingEpoch: Bool, supersedingPending: Bool = false) throws -> LocationApplicationRequest {
    if case .clearing = state.application { throw LocationSessionTransitionError.beginApplicationDuringClearing }
    if !supersedingPending, pendingRequest != nil { throw LocationSessionTransitionError.applicationAlreadyInProgress }

    guard let currentReadySession else {
      throw LocationSessionTransitionError.noReadySession
    }
    guard let desiredLocation = state.desiredLocation else {
      throw LocationSessionTransitionError.noDesiredLocation
    }
    guard let selectedMode else {
      throw LocationSessionTransitionError.noSelectedMode
    }

    let target = LocationInjectionTarget(
      stableDeviceID: currentReadySession.stableDeviceID,
      transport: currentReadySession.transport
    )

    let request = LocationApplicationRequest(
      id: UUID(),
      target: target,
      coordinate: desiredLocation,
      mode: selectedMode,
      sessionGeneration: currentReadySession.generation
    )

    // What is held on the device while this application is in flight: the active
    // receipt, or the one an in-flight application was already carrying (a joystick
    // step replacing a pending step). Nothing after a failure, loss or Clear.
    switch self.state.application {
    case .active(let receipt):
      self.state.heldWhileApplying = receipt
      self.phaseBeforeApplying = self.state.application
    case .applying:
      break
    case .idle, .uncertain, .lost, .clearing, .failed:
      self.state.heldWhileApplying = nil
      self.phaseBeforeApplying = self.state.application
    }
    if advancingEpoch { locationEpoch &+= 1 }
    self.pendingRequestIsQueued = false
    self.pendingRequest = request
    setApplicationPhase(.applying(requestID: request.id, coordinate: desiredLocation))

    return request
  }

  /// Accept a receipt matching the pending request.
  /// Validates requestID AND receipt.coordinate equals pendingRequest.coordinate.
  /// Only outcome `.applied` may activate. `.queued` must not activate or acknowledge.
  /// `.failed(code)` must not activate; sets application failed, consumes pending.
  /// Returns typed errors for mismatches.
  @discardableResult
  func accept(_ receipt: LocationInjectionReceipt) -> LocationSessionTransitionError? {
    accept(receipt, advancingEpoch: true)
  }

  /// `advancingEpoch` is false only for the reapply receipt inside `recover`.
  @discardableResult
  private func accept(
    _ receipt: LocationInjectionReceipt,
    advancingEpoch: Bool
  ) -> LocationSessionTransitionError? {
    guard let pendingRequest else {
      return .noPendingRequest
    }

    // A Clear owns the location dimension until it commits: a receipt that lands
    // mid-await must not overwrite `.clearing` with `.active` or `.failed`.
    if case .clearing = state.application {
      return .clearingInProgress
    }

    guard receipt.requestID == pendingRequest.id else {
      return .requestMismatch
    }

    guard receipt.coordinate == pendingRequest.coordinate else {
      return .coordinateMismatch
    }

    guard let currentReadySession,
          receipt.sessionGeneration >= currentReadySession.generation else {
      return .staleGeneration
    }
    // The bridge started a newer session for this exact request (it does after a
    // Clear, so older acknowledgements cannot reactivate). The receipt proves the
    // location applied on that session; the session is adopted below.
    let adoptsNewerSession = receipt.sessionGeneration > currentReadySession.generation

    guard receipt.transport == currentReadySession.transport else {
      return .requestMismatch
    }
    guard adoptsNewerSession
            || currentReadySession.endpointClass == .unresolved
            || receipt.endpointClass == currentReadySession.endpointClass else {
      return .requestMismatch
    }

    // Validate outcome
    switch receipt.outcome {
    case .applied:
      if adoptsNewerSession {
        // Same provisional endpoint rule as below: only the published connection
        // carries the acknowledged class; later lane fallbacks stay acceptable.
        self.currentReadySession = LocationSessionIdentity(
          stableDeviceID: currentReadySession.stableDeviceID,
          transport: currentReadySession.transport,
          endpointClass: currentReadySession.endpointClass,
          generation: receipt.sessionGeneration
        )
        self.state.connection = .ready(identity: LocationSessionIdentity(
          stableDeviceID: currentReadySession.stableDeviceID,
          transport: currentReadySession.transport,
          endpointClass: receipt.endpointClass,
          generation: receipt.sessionGeneration
        ))
      } else if currentReadySession.endpointClass == .unresolved {
        // Only provider acknowledgement may resolve a provisional endpoint.
        self.state.connection = .ready(identity: LocationSessionIdentity(
          stableDeviceID: currentReadySession.stableDeviceID,
          transport: currentReadySession.transport,
          endpointClass: receipt.endpointClass,
          generation: currentReadySession.generation
        ))
      }
      setApplicationPhase(.active(receipt: receipt))
      self.state.lastAcknowledgedReceipt = receipt
      self.pendingRequest = nil
      if advancingEpoch { locationEpoch &+= 1 }
      return nil
    case .queued:
      // .queued must not activate or acknowledge; leave applying/pending and mark as
      // queued so a follow-up Move or Joystick step may explicitly supersede it (BL-023).
      self.pendingRequestIsQueued = true
      return .receiptNotApplied
    case .failed(let code):
      // .failed must not activate; set application failed, consume pending
      setApplicationPhase(.failed(code))
      self.pendingRequest = nil
      if advancingEpoch { locationEpoch &+= 1 }
      return .applicationFailed
    }
  }

  /// Cancel only an in-flight proposal and restore the last acknowledged truth.
  @discardableResult
  func cancelPendingApplication(requestID: UUID? = nil) -> LocationSessionTransitionError? {
    guard let pendingRequest else { return .noPendingRequest }
    if let requestID, requestID != pendingRequest.id { return .requestMismatch }
    self.pendingRequest = nil
    // Restore what was true before this application: the active location it began
    // over, or the earlier phase. Restoring the last receipt as active after a failure
    // claimed a location the helper had already ended (review 2026-11-01).
    setApplicationPhase(
      phaseBeforeApplying
        ?? state.lastAcknowledgedReceipt.map(LocationApplicationPhase.active)
        ?? .idle
    )
    locationEpoch &+= 1
    return nil
  }

  /// Reject a request by ID, setting application to failed with error text.
  /// Returns requestMismatch if the ID doesn't match the pending request.
  @discardableResult
  func reject(requestID: UUID, error: Error) -> LocationSessionTransitionError? {
    guard let pendingRequest else {
      return .noPendingRequest
    }

    // A Clear owns the location dimension until it commits: a rejection landing
    // mid-await must not overwrite `.clearing` with `.failed`.
    if case .clearing = state.application {
      return .clearingInProgress
    }

    guard requestID == pendingRequest.id else {
      return .requestMismatch
    }

    let errorText = error.localizedDescription
    // P0-4 (audit #12, R-14) and AUD2-2: the provider applied it or may have; only the
    // durable confirmation or the helper's record failed. The location reads uncertain
    // until a reconciliation confirms it, never failed and never rolled back.
    if adoptsPossiblyHeldLocation(error, request: pendingRequest) {
      connectionLost(reason: errorText)
      return nil
    }
    // Connection-class rejections are not one-off failures: the channel to the
    // device is gone, so the connection becomes failed and the application
    // becomes uncertain while the last receipt is preserved (PRODUCT_REQUIREMENTS §4.2, §7.3).
    if let injectionError = error as? LocationInjectionError {
      switch injectionError {
      case .tunneldNotRunning, .deviceNotFound, .endpointUnreachable:
        connectionLost(reason: errorText)
        return nil
      default:
        break
      }
    }
    // The phone dropped out of usbmux: connection loss by definition.
    switch error as? PersistentLocationBridge.PersistentBridgeError {
    case .deviceNotVisible?, .localNetworkBlocked?, .transportSwitchCloseUnconfirmed?:
      // Not visible, or macOS blocks the helper's local network: no path to the phone.
      // Or a transport change could not confirm the old connection closed (P0-2): no
      // new connection opened, and the old one may still hold the last receipt.
      connectionLost(reason: errorText)
      if case .transportSwitchCloseUnconfirmed? = error as? PersistentLocationBridge.PersistentBridgeError {
        previousConnectionMayHoldLocation = true
      }
      return nil
    default:
      break
    }
    // The default five-mode path surfaces provider failures as PersistentBridgeError
    // carrying raw provider text (the socket helper does not type them). Recognize the
    // connection-loss signatures in that text so the primary path cannot report a
    // healthy connection over a dead endpoint (2026-10-24 false-connected incident;
    // found blocking by independent review 2026-10-25).
    if let bridgeError = error as? PersistentLocationBridge.PersistentBridgeError,
       let classified = DevLocationBridge.classifyProviderOutput(bridgeError.localizedDescription),
       classified.isConnectionLoss {
      connectionLost(reason: errorText)
      return nil
    }
    setApplicationPhase(.failed(errorText))
    self.pendingRequest = nil
    locationEpoch &+= 1
    return nil
  }

  /// Begin movement, changing movement phase to moving.
  func beginMovement(_ mode: LocationMode) {
    self.state.movement = .moving(mode)
  }

  /// Pause movement, changing movement phase to paused.
  func pauseMovement() {
    if case .moving(let mode) = self.state.movement {
      self.state.movement = .paused(mode)
    }
  }

  /// Stop movement, returning movement to idle.
  func stopMovement() {
    self.state.movement = .idle
  }

  /// Complete movement, deriving mode from current moving/paused first, else selected mode.
  func completeMovement() {
    let derivedMode: LocationMode?
    if case .moving(let mode) = self.state.movement {
      derivedMode = mode
    } else if case .paused(let mode) = self.state.movement {
      derivedMode = mode
    } else {
      derivedMode = selectedMode
    }

    if let derivedMode = derivedMode {
      self.state.movement = .completed(derivedMode)
    } else {
      self.state.movement = .idle
    }
  }

  func submit(_ event: LocationSessionLossEvent) {
    connectionLost(reason: event.reason)
  }

  /// Signal connection ready, storing the session identity for later use.
  func connectionReady(_ session: LocationSessionIdentity) {
    connectionReady(session, advancingEpoch: true)
  }

  /// `advancingEpoch` is false only for the session a `recover` burst rebuilds.
  private func connectionReady(_ session: LocationSessionIdentity, advancingEpoch: Bool) {
    if advancingEpoch {
      // A provisional (.unresolved) ready session for the device being recovered is
      // ordinary session establishment, not a newer generation: the burst's own
      // establishSession re-selects the phone and the selection observer publishes
      // exactly this. It carries no location truth, so it must not supersede the
      // burst. Any other ready session (another device, a resolved endpoint, a held
      // session's device) does.
      let isProvisionalForRecoverable = session.endpointClass == .unresolved
        && session.stableDeviceID == recoverableDeviceID
      if !isProvisionalForRecoverable { locationEpoch &+= 1 }
    }
    reconnectingRecoveryID = nil
    self.currentReadySession = session
    self.state.connection = .ready(identity: session)
  }

  /// The user stopped the device connection, which ended the held location on the
  /// device (closing the DVT session is the real clear). Unlike a loss, the outcome
  /// is known: nothing is applied, there is no receipt to restore, and the desired
  /// location is kept so Move can apply it again.
  func locationEndedByStop() {
    self.pendingRequest = nil
    self.state.lastAcknowledgedReceipt = nil
    setApplicationPhase(.idle)
    self.state.movement = .idle
    locationEpoch &+= 1
  }

  /// Signal connection lost, preserving desired state.
  /// Nils pendingRequest so late accept/reject returns noPending.
  /// During a Clear only the connection dimension changes: the Clear owns the location
  /// dimension until it returns (it commits idle when the injector confirmed it, failed
  /// otherwise). A loss that moved the phase off `.clearing` mid-await wedged a Clear the
  /// helper had confirmed and let `beginApplication` past its Clear guard (live 2026-11-01).
  func connectionLost(reason: String) {
    connectionLost(reason: reason, advancingEpoch: true)
  }

  /// `advancingEpoch` is false only for the failure a `recover` burst reports for its
  /// own failed attempt: the burst already owns that generation.
  private func connectionLost(reason: String, advancingEpoch: Bool) {
    if advancingEpoch { locationEpoch &+= 1 }
    let nothingHeld = holdsNothingKnown // D4: read before the reset below
    reconnectingRecoveryID = nil
    self.previousSession = self.currentReadySession ?? self.previousSession
    self.currentReadySession = nil
    self.pendingRequest = nil
    self.state.connection = .failed(reason)
    self.connectionFailureEpoch &+= 1

    if case .moving(let mode) = self.state.movement {
      self.state.movement = .paused(mode)
    }

    if nothingHeld || isClearingApplication { return }
    setApplicationPhase(.uncertain(
      lastReceipt: self.state.lastAcknowledgedReceipt,
      reason: reason
    ))
  }

  /// Reconnects the same stable device and reapplies the desired coordinate.
  /// A movement the loss paused ends (idle) once a current-generation receipt is applied:
  /// AppState cancels every movement engine on a loss, so restoring `.moving` showed a run
  /// with no worker (§4.4). The location holds; the user starts movement again.
  /// `prepareSession` readies the device for injection after the session is rebuilt and
  /// before the reapply (the Developer Disk Image mount: with none mounted the DVT command
  /// completes and the phone does not move). It throwing is a failed attempt; the
  /// connection stays reconnecting until a reapply is acknowledged.
  func recover(
    strategy: ReconnectionStrategy,
    sleeper: any RecoverySleeping = TaskRecoverySleeper(),
    establishSession: @escaping @MainActor (
      _ attempt: Int,
      _ previousSession: LocationSessionIdentity?
    ) async throws -> LocationSessionIdentity,
    prepareSession: (@MainActor (_ candidate: LocationSessionIdentity) async throws -> Void)? = nil
  ) async -> LocationSessionTransitionError? {
    guard state.desiredLocation != nil else { return .noDesiredLocation }
    guard let originalSession = previousSession else { return .noReadySession }
    // The generation this burst owns. Every Clear, Stop, fresh apply or receipt, newer
    // ready session, loss or adopted session bumps `locationEpoch`; a completion that
    // lands after that belongs to the newer generation and must not be overwritten by
    // this burst's failure finish. The burst claims a fresh generation itself so a
    // second recover supersedes the first even with no transition between them.
    locationEpoch &+= 1
    let epoch = locationEpoch
    recoverySerial &+= 1
    let burstID = recoverySerial
    guard strategy.maxAttempts > 0 else {
      finishRecoveryFailure(reason: "Recovery exhausted", epoch: epoch, burstID: burstID)
      return .recoveryExhausted
    }

    for attempt in 1...strategy.maxAttempts {
      if Task.isCancelled || epoch != locationEpoch {
        finishRecoveryFailure(reason: "Recovery cancelled", epoch: epoch, burstID: burstID)
        return .recoveryCancelled
      }

      beginRecovery(attempt: attempt)
      reconnectingRecoveryID = burstID

      do {
        let previous = previousSession ?? originalSession
        let candidate = try await establishSession(attempt, previous)
        // A burst cancelled while it was rebuilding the session (Clear, Stop, Reconnect,
        // Move) must not send the location afterwards.
        try Task.checkCancellation()
        guard epoch == locationEpoch else { throw CancellationError() }
        guard candidate.stableDeviceID == originalSession.stableDeviceID else {
          throw LocationSessionTransitionError.stableDeviceMismatch
        }
        guard candidate.generation > previous.generation else {
          throw LocationSessionTransitionError.staleGeneration
        }
        if let prepareSession {
          try await prepareSession(candidate)
          // Clear, Stop, Reconnect or Move during the preparation: send nothing.
          try Task.checkCancellation()
          guard epoch == locationEpoch else { throw CancellationError() }
        }

        connectionReady(candidate, advancingEpoch: false)
        let request = try beginApplication(advancingEpoch: false)
        let receipt = try await injector.apply(request)
        try Task.checkCancellation()
        guard epoch == locationEpoch else { throw CancellationError() }
        if let transitionError = accept(receipt, advancingEpoch: false) {
          throw transitionError
        }

        switch state.movement {
        case .moving, .paused:
          state.movement = .idle
        case .idle, .completed:
          break
        }
        return nil
      } catch is CancellationError {
        finishRecoveryFailure(reason: "Recovery cancelled", epoch: epoch, burstID: burstID)
        return .recoveryCancelled
      } catch {
        guard epoch == locationEpoch else {
          // Superseded while this attempt was out: whoever bumped the generation owns
          // what happens next. finishRecoveryFailure repairs only a `.reconnecting`
          // this burst published, then drops the stale completion.
          finishRecoveryFailure(reason: "Recovery cancelled", epoch: epoch, burstID: burstID)
          return .recoveryCancelled
        }
        if case .appliedButUnconfirmed(let receipt, _)? = error as? LocationInjectionError {
          adoptUnconfirmedReceipt(receipt)
        }
        if currentReadySession != nil {
          connectionLost(reason: error.localizedDescription, advancingEpoch: false)
        } else {
          setApplicationPhase(.uncertain(
            lastReceipt: state.lastAcknowledgedReceipt,
            reason: error.localizedDescription
          ))
        }
        // P0-3 / PR 24 round 4: unconfirmed transport close or active runtime rebuild ends
        // the burst immediately without further attempts.
        if let abort = abortRecoveryError(for: error, epoch: epoch, burstID: burstID) {
          return abort
        }
      }

      guard attempt < strategy.maxAttempts else { break }
      do {
        try await sleeper.sleep(seconds: strategy.delayForAttempt(attempt))
      } catch {
        finishRecoveryFailure(reason: "Recovery cancelled", epoch: epoch, burstID: burstID)
        return .recoveryCancelled
      }
    }

    // A burst cancelled while its last helper command was out (Move, Reconnect, Clear,
    // Quit) did not run out of attempts: whoever cancelled it owns what happens next, so
    // it must not re-arm automatic reconnect behind them.
    if Task.isCancelled || epoch != locationEpoch {
      finishRecoveryFailure(reason: "Recovery cancelled", epoch: epoch, burstID: burstID)
      return .recoveryCancelled
    }
    finishRecoveryFailure(reason: "Recovery exhausted", epoch: epoch, burstID: burstID)
    return .recoveryExhausted
  }

  /// Reports a burst's terminal failure — but only while the burst still owns the
  /// location dimension (`epoch == locationEpoch`). A Clear, Stop, fresh apply or newer
  /// session published meanwhile keeps its state. The one exception is a `.reconnecting`
  /// this same burst published: nothing else is reconnecting, so it is failed honestly
  /// rather than left claiming a live retry loop.
  private func finishRecoveryFailure(reason: String, epoch: UInt64, burstID: UInt64) {
    guard epoch == locationEpoch else {
      if reconnectingRecoveryID == burstID, case .reconnecting = state.connection {
        state.connection = .failed(reason)
        connectionFailureEpoch &+= 1
        reconnectingRecoveryID = nil
      }
      return
    }
    reconnectingRecoveryID = nil
    currentReadySession = nil
    pendingRequest = nil
    state.connection = .failed(reason)
    connectionFailureEpoch &+= 1
    setApplicationPhase(.uncertain(
      lastReceipt: state.lastAcknowledgedReceipt,
      reason: reason
    ))
    locationEpoch &+= 1
  }

  /// Begin recovery with exact attempt number.
  func beginRecovery(attempt: Int) {
    self.state.connection = .reconnecting(previousGeneration: previousSession?.generation, attempt: attempt)
  }

  /// Restore provider-acknowledged held truth after adopting a managed helper.
  /// Movement engines are never resumed automatically after relaunch.
  @discardableResult
  func adoptHeldSession(
    identity: LocationSessionIdentity,
    receipt: LocationInjectionReceipt
  ) -> LocationSessionTransitionError? {
    guard case .applied = receipt.outcome else { return .receiptNotApplied }
    guard receipt.sessionGeneration == identity.generation else { return .staleGeneration }
    guard receipt.transport == identity.transport,
          receipt.endpointClass == identity.endpointClass else {
      return .requestMismatch
    }
    guard let actualChannel = receipt.actualChannel,
          actualChannel.isSupported,
          actualChannel.endpointClass == identity.endpointClass else {
      return .requestMismatch
    }

    // The helper picks its own lane; a restored session must accept a later receipt
    // over another one (review 2026-11-01). The published connection keeps the
    // restored class until a receipt says otherwise.
    currentReadySession = LocationSessionIdentity(
      stableDeviceID: identity.stableDeviceID,
      transport: identity.transport,
      endpointClass: .unresolved,
      generation: identity.generation
    )
    previousSession = nil
    pendingRequest = nil
    selectedMode = .teleport
    reconnectingRecoveryID = nil
    state.connection = .ready(identity: identity)
    state.desiredLocation = receipt.coordinate
    state.lastAcknowledgedReceipt = receipt
    setApplicationPhase(.active(receipt: receipt))
    state.movement = .idle
    locationEpoch &+= 1
    return nil
  }

  /// Clear state and target.
  /// Uses a target captured before delivery quiescence, or the current ready session.
  /// A captured target does not restore connection readiness.
  /// Sets clearing phase before awaiting injector.
  /// Snapshots ready session and marks `.clearing`.
  /// Prevents `beginApplication` while clearing with a typed transition error.
  /// A Clear the injector confirmed (it returned without throwing) is device truth: the
  /// device holds no simulated location, so the location dimension becomes idle even if
  /// the ready session changed during the await (a connection loss or a re-selected
  /// device, live 2026-11-01). A connection loss leaves the phase `.clearing`
  /// (`connectionLost`) and only fails the connection dimension, which this method does
  /// not touch. Movement stays as Clear's caller set it.
  /// On success: sets desiredLocation=nil, lastAcknowledgedReceipt=nil, heldWhileApplying=nil,
  /// application=.idle, pending=nil, returns nil.
  /// On failure: retains desired/ack/connection/movement, sets failed, returns clearFailed.
  /// Callers must not begin an application while a Clear is awaited (AppState gates every
  /// path on its Clear task): the confirmed Clear overwrites whatever phase it finds.
  func clear(targetSession: LocationSessionIdentity? = nil) async -> LocationSessionTransitionError? {
    lastClearTarget = targetSession ?? self.currentReadySession
    guard let currentReadySession = lastClearTarget else {
      return .clearUnavailable
    }

    // The pending application is superseded by the Clear: its receipt must not
    // activate afterwards, and a later `accept`/`reject` finds nothing to consume.
    self.pendingRequest = nil
    self.phaseBeforeApplying = nil
    setApplicationPhase(.clearing)
    locationEpoch &+= 1

    do {
      let target = LocationInjectionTarget(
        stableDeviceID: currentReadySession.stableDeviceID,
        transport: currentReadySession.transport
      )
      try await injector.clear(target: target, session: currentReadySession)
      commitConfirmedClear()
      return nil
    } catch LocationInjectionError.noHeldSession {
      // Nothing was sent: the injector holds no session for this identity. The phase
      // stays `.clearing` for the caller, which asks the helper and commits with
      // `commitConfirmedClear`, `commitClearWithoutHeldSession` or `failClear`.
      return .noHeldSession
    } catch LocationInjectionError.clearedButUnconfirmed(let reason) {
      // P0-4: the provider ended the session; only the durable confirmation failed.
      // Nothing is held or desired; the location is uncertain, and Move is not blocked.
      commitClearWithoutHeldSession(reason: reason)
      return .clearUnconfirmed
    } catch {
      failClear(reason: error.localizedDescription)
      return .clearFailed
    }
  }

  /// P0-4: a receipt the provider acknowledged whose durable confirmation failed is the
  /// last thing the phone was told: it replaces the older receipt.
  private func adoptUnconfirmedReceipt(_ receipt: LocationInjectionReceipt?) {
    guard let receipt else { return }
    state.lastAcknowledgedReceipt = receipt
    adoptPhoneRecord(receipt.coordinate)
  }

  /// The device holds no simulated location (a Clear the injector or the helper
  /// confirmed): the location dimension is idle and nothing is desired or held.
  func commitConfirmedClear() {
    replaceDesiredLocation(nil)
    self.state.lastAcknowledgedReceipt = nil
    self.state.heldWhileApplying = nil
    setApplicationPhase(.idle)
    self.pendingRequest = nil
    self.phaseBeforeApplying = nil
    locationEpoch &+= 1
  }

  /// A Clear of a session this Mac never held, after the helper confirmed it holds no
  /// connection to the phone. The held session ended with that connection, but nothing
  /// confirmed it on the phone, so the location is uncertain with no receipt: nothing is
  /// claimed held, nothing is reapplied (no receipt, no desired location), and Clear
  /// stays available once the phone is connected again (PRODUCT_REQUIREMENTS 4.2, 5.2).
  func commitClearWithoutHeldSession(reason: String) {
    replaceDesiredLocation(nil)
    self.state.lastAcknowledgedReceipt = nil
    self.state.heldWhileApplying = nil
    setApplicationPhase(.uncertain(lastReceipt: nil, reason: reason))
    self.pendingRequest = nil
    self.phaseBeforeApplying = nil
    locationEpoch &+= 1
  }

  /// A Clear that did not complete: desired, receipt, connection and movement stay.
  func failClear(reason: String) {
    setApplicationPhase(.failed(reason))
    locationEpoch &+= 1
  }
}

extension LocationSessionCoordinator {
  /// P0-4 and AUD2-2: whether the phone may hold this rejected request's location. An
  /// acknowledgement whose durable confirmation failed keeps its receipt; a helper that
  /// could not record its ownership (`location_may_be_active`) keeps the request's
  /// coordinate as possibly held, with no receipt. Either way the location reads uncertain
  /// and the next recovery reapplies it: never a plain "nothing applied".
  fileprivate func adoptsPossiblyHeldLocation(_ error: Error, request: LocationApplicationRequest) -> Bool {
    if case .appliedButUnconfirmed(let receipt, _)? = error as? LocationInjectionError {
      adoptUnconfirmedReceipt(receipt)
      return true
    }
    if error is LocationMayBeActiveError {
      adoptPhoneRecord(request.coordinate)
      return true
    }
    return false
  }

  /// A new point (Move) or a Clear replaces the desired point; a staged pick goes with it.
  /// Reapply applies the point already desired and keeps the staged pick (AUD2-2c).
  /// One write of the published state: observers see one change per pick.
  fileprivate func replaceDesiredLocation(_ coordinate: LocationCoordinate?) {
    var next = state
    if coordinate == nil || coordinate != next.desiredLocation { next.stagedPick = nil }
    next.desiredLocation = coordinate
    state = next
  }

  /// AUD2-2c/2d: a map pick. Whenever the phone may hold a point (held, reply pending,
  /// Uncertain, lost), that point stays the record recovery, reconnect and Reapply send; a
  /// different pick is staged (shown, sent only by Move) and picking that point again ends it.
  /// With nothing on the phone (idle, clearing, failed) it is the same as `select`.
  func stage(_ coordinate: LocationCoordinate, mode: LocationMode) {
    guard state.application.mayHoldPoint, let recoveryPoint = state.desiredLocation else {
      return select(coordinate, mode: mode)
    }
    state.stagedPick = coordinate == recoveryPoint ? nil : coordinate
  }

  /// AUD2-2b: the phone's record takes `coordinate`; a newer pick made while the reply was
  /// out is kept as the staged pick (visible, movable, sent only by Move), never discarded.
  fileprivate func adoptPhoneRecord(_ coordinate: LocationCoordinate) {
    var next = state
    if let pick = next.desiredLocation, pick != coordinate { next.stagedPick = pick }
    next.desiredLocation = coordinate
    state = next
  }
}

extension LocationApplicationPhase {
  /// AUD2-2d: the states in which the phone may hold the desired point.
  var mayHoldPoint: Bool {
    switch self {
    case .active, .applying, .uncertain, .lost: return true
    case .idle, .clearing, .failed: return false
    }
  }
}

// D4: Uncertain only when the location is genuinely unknown.
extension LocationSessionCoordinator {
  /// Positive evidence that nothing is held: Idle, no receipt, nothing held while applying,
  /// nothing in flight and no old connection that may still hold a location. A loss then
  /// leaves the location Idle instead of Uncertain.
  fileprivate var holdsNothingKnown: Bool {
    state.application == .idle && state.lastAcknowledgedReceipt == nil && state.heldWhileApplying == nil
      && pendingRequest == nil && !previousConnectionMayHoldLocation
  }

  fileprivate var isClearingApplication: Bool {
    if case .clearing = state.application { return true }
    return false
  }

  fileprivate func abortRecoveryError(
    for error: Error, epoch: UInt64, burstID: UInt64
  ) -> LocationSessionTransitionError? {
    if case .transportSwitchCloseUnconfirmed? = error as? PersistentLocationBridge.PersistentBridgeError {
      finishRecoveryFailure(reason: error.localizedDescription, epoch: epoch, burstID: burstID)
      previousConnectionMayHoldLocation = true
      return .transportCloseUnconfirmed
    }
    if error is ManagedRuntimeChangeError {
      finishRecoveryFailure(reason: error.localizedDescription, epoch: epoch, burstID: burstID)
      return .runtimeChanging
    }
    return nil
  }

  /// Clear any ready/recoverable connection state when the user explicitly forgets
  /// the selected device (BL-021 / AUDIT-18 item 4). Never discards an in-flight
  /// application so an already-sent or pending command's receipt cannot be dropped.
  func connectionUnavailable() {
    guard pendingRequest == nil else { return }
    currentReadySession = nil
    previousSession = nil
    reconnectingRecoveryID = nil
    state.connection = .unavailable
    locationEpoch &+= 1
  }

  /// True while a non-queued application request is actively awaiting a reply (BL-023).
  var hasActiveNonQueuedApplication: Bool {
    pendingRequest != nil && !pendingRequestIsQueued
  }

  /// Identifier of a `.queued` pending request that a newer Move or Joystick step may supersede.
  var queuedPendingRequestID: UUID? {
    pendingRequestIsQueued ? pendingRequest?.id : nil
  }

  /// Releases a pending request whose returned receipt failed validation (BL-023).
  /// When the receipt reported `.applied`, the device may hold an unverified location,
  /// so transition to `.uncertain` (keeping `lastAcknowledgedReceipt` as context)
  /// instead of falsely restoring `.idle` or `.active`. Otherwise cancel cleanly.
  @discardableResult
  func releaseRejectedPendingApplication(
    requestID: UUID,
    outcome: LocationInjectionOutcome,
    reason: String
  ) -> LocationSessionTransitionError? {
    if case .applied = outcome {
      guard let pendingRequest else { return .noPendingRequest }
      guard requestID == pendingRequest.id else { return .requestMismatch }
      self.pendingRequest = nil
      setApplicationPhase(.uncertain(lastReceipt: state.lastAcknowledgedReceipt, reason: reason))
      locationEpoch &+= 1
      return nil
    }
    return cancelPendingApplication(requestID: requestID)
  }
}
