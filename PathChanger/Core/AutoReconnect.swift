//
//  AutoReconnect.swift
//  PathChanger
//
//  Automatic reconnect after a connection loss the user did not cause
//  (PRODUCT_REQUIREMENTS §7.3, owner decision 2026-11-02). Overnight 2026-11-01 the
//  owner left with the phone for about an hour: the one bounded recovery burst ended
//  "recoveryExhausted" and nothing tried again when the phone came back.
//
//  The pure rules live here; AppState owns the waiting task. Reconnecting goes only
//  through the location helper's unprivileged path (the recovery burst reapplies via
//  the injector, which opens the helper's device connection). It never starts or
//  restarts a tunnel process, never elevates, and never lifts a Stop's command block.
//

import Foundation
import Combine

/// Whether PathChanger may wait for a lost phone and reapply its held location on its own.
enum AutoReconnectPolicy {
    struct Inputs: Equatable {
        /// Off under test hosts and previews: derives from `AppRuntimeEnvironment`.
        var isEnabled: Bool
        /// Stop Tunnel or Clear since the last Start, Move or Reconnect.
        var isLatchedByUser: Bool
        /// A Clear is running or unconfirmed.
        var hasClearPending: Bool
        var application: LocationApplicationPhase
        var hasAcknowledgedReceipt: Bool
        /// The stable device the lost session belonged to.
        var awaitedDeviceID: String?
        var selectedDeviceID: String?
    }

    enum Refusal: Equatable {
        case disabled
        case stoppedByUser
        case clearPending
        /// No acknowledged location is held and lost. After a successful Clear the last
        /// point is only staged (desired, no receipt, idle) and is never sent on its own.
        case nothingHeld
        case noDevice
        /// The user selected another device; reconnecting would re-select the old one.
        case otherDeviceSelected
    }

    enum Decision: Equatable {
        case wait(deviceID: String)
        case refuse(Refusal)
    }

    static func evaluate(_ inputs: Inputs) -> Decision {
        guard inputs.isEnabled else { return .refuse(.disabled) }
        guard !inputs.isLatchedByUser else { return .refuse(.stoppedByUser) }
        guard !inputs.hasClearPending else { return .refuse(.clearPending) }
        switch inputs.application {
        case .uncertain, .lost:
            guard inputs.hasAcknowledgedReceipt else { return .refuse(.nothingHeld) }
        case .idle, .applying, .active, .clearing, .failed:
            return .refuse(.nothingHeld)
        }
        guard let deviceID = inputs.awaitedDeviceID else { return .refuse(.noDevice) }
        if let selected = inputs.selectedDeviceID, selected != deviceID {
            return .refuse(.otherDeviceSelected)
        }
        return .wait(deviceID: deviceID)
    }
}

/// How often the waiting task may try. A burst is the existing bounded recovery
/// (5 attempts, about 1/2/4/8 s apart); these numbers space the bursts.
enum AutoReconnectSchedule {
    static let minimumSpacing: TimeInterval = 20
    static let fallbackBase: TimeInterval = 60
    static let maximumDelay: TimeInterval = 300

    /// The least time between the end of a failed burst and the next one, doubling per
    /// consecutive failure up to five minutes. No wait before the first burst.
    static func spacing(afterFailedBursts failedBursts: Int) -> TimeInterval {
        guard failedBursts > 0 else { return 0 }
        return backoff(base: minimumSpacing, failedBursts: failedBursts)
    }

    /// How long to wait for the phone to show up before trying anyway (visibility may
    /// never update, e.g. usbmux stops listing a phone Bonjour still reaches).
    static func fallbackDelay(afterFailedBursts failedBursts: Int) -> TimeInterval {
        backoff(base: fallbackBase, failedBursts: max(failedBursts, 1))
    }

    private static func backoff(base: TimeInterval, failedBursts: Int) -> TimeInterval {
        // 2^8 already exceeds the cap; bounding the exponent avoids overflow.
        min(base * pow(2, Double(min(failedBursts - 1, 8))), maximumDelay)
    }
}

/// P0-4 (owner, 2026-11-29): automatic recovery after a loss the user did not cause
/// stops after at most `maxBursts` bursts or `maxDuration` since the wait began,
/// whichever comes first. Pure: the caller passes the time (an injected clock in tests).
struct AutoReconnectBudget: Equatable {
    enum Limit: Equatable {
        case bursts
        case duration
    }

    static let maxBursts = 10
    static let maxDuration: TimeInterval = 30 * 60

    let startedAt: Date
    /// The receipt held when the budget began: a newer one means the location was
    /// applied again since, so a later loss is a new episode with a new budget.
    let heldReceiptID: UUID?
    private(set) var bursts = 0

    init(startedAt: Date, heldReceiptID: UUID?) {
        self.startedAt = startedAt
        self.heldReceiptID = heldReceiptID
    }

    mutating func recordBurst() {
        bursts += 1
    }

    /// The limit reached at `now`, if any (bursts first when both are).
    func exhaustedLimit(now: Date) -> Limit? {
        if bursts >= Self.maxBursts { return .bursts }
        if now.timeIntervalSince(startedAt) >= Self.maxDuration { return .duration }
        return nil
    }

    /// Time left before the duration limit, never negative.
    func remainingTime(now: Date) -> TimeInterval {
        max(0, Self.maxDuration - now.timeIntervalSince(startedAt))
    }
}

/// What the waiting task depends on, injectable for tests.
struct AutomaticReconnectEnvironment {
    var isEnabled: Bool
    var sleeper: any RecoverySleeping
    var now: @MainActor () -> Date
    /// The strategy for each burst; nil uses the reliability manager's, like the first one.
    var burstStrategy: ReconnectionStrategy?

    /// Production: real time.
    static func live(isEnabled: Bool) -> AutomaticReconnectEnvironment {
        AutomaticReconnectEnvironment(
            isEnabled: isEnabled,
            sleeper: TaskRecoverySleeper(),
            now: { Date() },
            burstStrategy: nil
        )
    }
}

/// One wait for "the phone is visible again" (or a RemotePairing advert hint) or a
/// fallback timeout, cancelable. A signal that arrives while nobody waits is kept for the
/// next wait; a kept visibility signal outranks a kept advert.
@MainActor
final class AutoReconnectWaiter {
    enum Wake: Hashable {
        /// The device tunnel is live again (live 2026-11-03: it came back 12 s before the
        /// reapply, which waited out the burst spacing). Ends the spacing too.
        case tunnelLive
        /// usbmux or mobdev2 lists the awaited phone again.
        case reachable
        /// Only a RemotePairing advert appeared: a hint, never visibility (review
        /// 2026-11-03 issue 11).
        case remotePairingAdvert
        case timeout
        case cancelled

        /// Why the wait ended, as the reconnect logs it.
        var logText: String {
            switch self {
            case .tunnelLive: return "The tunnel is live again"
            case .reachable: return "The phone is visible again"
            case .remotePairingAdvert: return "A RemotePairing advert appeared (a hint, not visibility)"
            case .timeout, .cancelled: return "Fallback timer"
            }
        }

        /// Which signal a pending one keeps when several arrive: the strongest.
        fileprivate var strength: Int {
            switch self {
            case .tunnelLive: return 3
            case .reachable: return 2
            case .remotePairingAdvert: return 1
            case .timeout, .cancelled: return 0
            }
        }
    }

    private var continuation: CheckedContinuation<Wake, Never>?
    private var waitID: UInt64 = 0
    private var pendingSignal: Wake?
    /// The signals that end the wait in progress (nil: every signal).
    private var endingSignals: Set<Wake>?

    func signalTunnelLive() {
        signal(.tunnelLive)
    }

    func signalReachable() {
        signal(.reachable)
    }

    func signalRemotePairingAdvert() {
        signal(.remotePairingAdvert)
    }

    func discardPendingSignal() {
        pendingSignal = nil
    }

    private func signal(_ wake: Wake) {
        if continuation != nil, endingSignals?.contains(wake) ?? true {
            finish(wake, waitID: waitID)
        } else if wake.strength >= (pendingSignal?.strength ?? 0) {
            pendingSignal = wake
        }
    }

    /// Waits for a signal, the timeout, or cancellation. With `endingOn`, only those
    /// signals end the wait; others stay pending for the next one.
    func wait(
        timeout: TimeInterval,
        sleeper: any RecoverySleeping,
        endingOn ending: Set<Wake>? = nil
    ) async -> Wake {
        guard !Task.isCancelled else { return .cancelled }
        if let pending = pendingSignal, ending?.contains(pending) ?? true {
            pendingSignal = nil
            return pending
        }
        waitID &+= 1
        let id = waitID
        let timer = Task { @MainActor [weak self] in
            do {
                try await sleeper.sleep(seconds: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.finish(.timeout, waitID: id)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Wake, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                } else {
                    // One wait at a time: a wait still stored (its cancel hop not run yet)
                    // ends as cancelled instead of being dropped, which hung its task.
                    if let previous = self.continuation {
                        self.continuation = nil
                        previous.resume(returning: .cancelled)
                    }
                    self.continuation = continuation
                    self.endingSignals = ending
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.cancelled, waitID: id) }
        }
    }

    private func finish(_ wake: Wake, waitID id: UInt64) {
        guard id == waitID, let continuation else { return }
        self.continuation = nil
        endingSignals = nil
        continuation.resume(returning: wake)
    }
}

// MARK: - Tunnel auto-reconnect (live 2026-11-03)

/// The tunnel lifecycle as automatic and manual reconnect see it. `TunneldManager` is the
/// only production conformer; it stays the one lifecycle owner.
@MainActor
extension TunnelReconnectControlling {
    var isStopDisconnectUnconfirmed: Bool { false }
}

protocol TunnelReconnectControlling: AnyObject {
    var preferredMode: TunnelMode { get }
    /// The state machine's state now (the published copy lags one run-loop hop).
    var lifecycleState: TunnelState { get }
    /// Every lifecycle transition, synchronously.
    var lifecycleStatePublisher: AnyPublisher<TunnelState, Never> { get }
    /// Stop Tunnel since the last explicit Start.
    var isStoppedByUser: Bool { get }
    /// Stop's disconnect outcome is not confirmed (failed, not asked, unidentified) (G5 U3 W1).
    var isStopDisconnectUnconfirmed: Bool { get }
    /// The device the lost tunnel belonged to, kept when discovery deselects it.
    var reconnectDeviceId: String? { get }
    /// The last Start's failure, if any.
    var lastError: String? { get }
    /// Facts the reconnect depends on that are not lifecycle transitions: the preferred
    /// mode changed, Stop Tunnel was pressed (also when the state machine ignores it), the
    /// Stop latch was lifted.
    var reconnectControlChanges: AnyPublisher<Void, Never> { get }
    func startTunnelAutomatically(deviceId: String) async
    func reconnectTunnel(deviceId: String?) async
    /// Stop Tunnel: latches until an explicit Start or Reconnect.
    func stopTunnel()
}

/// Whether and when PathChanger reopens the tunnel itself. Pure: the driver supplies the
/// facts and the time. Only helper modes (the helper's unprivileged connection) qualify;
/// a Stop Tunnel ends it, Clear does not (Clear only blocks a location reapply).
enum TunnelAutoReconnectPolicy {
    /// The first periodic attempt, doubling per failed attempt up to `maximumRetryDelay`.
    static let firstRetryDelay: TimeInterval = 5
    static let maximumRetryDelay: TimeInterval = 30
    /// The phone coming back tries at once, but never sooner than this after the last try,
    /// so a source that flickers cannot drive attempts back to back.
    static let visibilitySpacing: TimeInterval = 2
    /// How long to look away while someone else's Start or Stop runs (a state change
    /// wakes the driver sooner).
    static let busyRecheck: TimeInterval = 5
    /// AUDIT-11: a reconnect stops after the location recovery's 30 minutes from the loss
    /// (PRODUCT_REQUIREMENTS 7.4) or after `maximumAttempts` attempts, whichever comes
    /// first. The cap is about twice what the retry timer alone makes in that time, so signs
    /// of the phone cannot drive attempts without end. Only an explicit user action, or a
    /// tunnel live for `stableResetInterval`, starts a new budget.
    static let maximumDuration: TimeInterval = AutoReconnectBudget.maxDuration
    static let maximumAttempts = 120
    static let stableResetInterval: TimeInterval = 60

    struct Inputs: Equatable {
        var isEnabled: Bool
        var mode: TunnelMode
        var isStoppedByUser: Bool
        var tunnel: TunnelState
        /// The remembered device, kept when discovery deselects it.
        var deviceID: String?
        /// The device appeared in usbmux (USB or Network) or mobdev2 Bonjour since the last
        /// try, or a RemotePairing advert appeared (a hint only: its name is opaque).
        var phoneBecameVisible: Bool
        /// Since the loss, then since the last attempt ended.
        var secondsSinceLastTry: TimeInterval
        var failedAttempts: Int
        /// The phone became visible, or an admitted advert arrived, while the last attempt
        /// ran: one follow-up attempt is due as soon as it ended.
        var followUpDue: Bool = false
        /// Since the loss that began this budget.
        var secondsSinceLoss: TimeInterval = 0
        /// Attempts made in this budget, successful or not.
        var attemptsSinceLoss = 0
        /// A runtime rebuild would refuse the start: wait for it without spending an attempt.
        var isRuntimeChanging = false
    }

    enum Refusal: Equatable {
        case disabled
        case stoppedByUser
        case connected
        case noDevice
        case budgetExhausted(BudgetLimit)
    }

    enum BudgetLimit: Equatable {
        case attempts
        case duration
    }

    enum Decision: Equatable {
        case stop(Refusal)
        /// A Start or Stop is in flight: never overlap it; look again after `seconds`
        /// (`busyRecheck`, capped to what is left of the budget).
        case busy(seconds: TimeInterval)
        case wait(seconds: TimeInterval)
        case attempt(deviceID: String)
    }

    static func retryDelay(afterFailedAttempts failedAttempts: Int) -> TimeInterval {
        // 2^3 already exceeds the cap; bounding the exponent avoids overflow.
        min(firstRetryDelay * pow(2, Double(min(max(failedAttempts, 0), 8))), maximumRetryDelay)
    }

    static func evaluate(_ inputs: Inputs) -> Decision {
        guard inputs.isEnabled else { return .stop(.disabled) }
        guard !inputs.isStoppedByUser else { return .stop(.stoppedByUser) }
        if case .running = inputs.tunnel { return .stop(.connected) }
        // PR 16 review: the budget also ends the wait for a Start or Stop in flight (ending
        // the reconnect starts nothing, so it never overlaps one).
        if let limit = exhaustedLimit(inputs) { return .stop(.budgetExhausted(limit)) }
        // No wait outlasts the budget: the 30 minutes end even with no wake.
        let remaining = maximumDuration - max(inputs.secondsSinceLoss, 0)
        // PR 24 review round 2: the attempt counts and the follow-up flags stay as they are.
        if inputs.isRuntimeChanging {
            return .busy(seconds: min(TunnelAutoReconnector.runtimeChangeRecheckSeconds, remaining))
        }
        switch inputs.tunnel {
        case .starting, .stopping:
            return .busy(seconds: min(busyRecheck, remaining))
        case .idle, .error, .running:
            break
        }
        guard let deviceID = inputs.deviceID, ArgumentSanitizer.isValidDeviceUDID(deviceID) else {
            return .stop(.noDevice)
        }
        // A sign the phone is back arrived while the last attempt ran: try once more now.
        if inputs.followUpDue { return .attempt(deviceID: deviceID) }
        let since = max(inputs.secondsSinceLastTry, 0)
        if inputs.phoneBecameVisible {
            return since >= visibilitySpacing ? .attempt(deviceID: deviceID) : .wait(seconds: min(visibilitySpacing - since, remaining))
        }
        let delay = retryDelay(afterFailedAttempts: inputs.failedAttempts)
        return since >= delay ? .attempt(deviceID: deviceID) : .wait(seconds: min(delay - since, remaining))
    }

    /// The budget limit reached, if any (attempts first when both are).
    static func exhaustedLimit(_ inputs: Inputs) -> BudgetLimit? {
        if inputs.attemptsSinceLoss >= maximumAttempts { return .attempts }
        if inputs.secondsSinceLoss >= maximumDuration { return .duration }
        return nil
    }

    /// The notice under the tunnel pill once a reconnect ran out of budget.
    static func exhaustedText(_ limit: BudgetLimit) -> String {
        let reason: String
        switch limit {
        case .attempts: reason = "after \(maximumAttempts) attempts"
        case .duration: reason = "after \(Int(maximumDuration / 60)) minutes"
        }
        return "PathChanger stopped trying to reconnect to the iPhone \(reason). Keep it unlocked and on "
            + "this Wi-Fi, or connect the cable, then click the tunnel button to reconnect."
    }
}

struct TunnelAutoReconnectEnvironment {
    var isEnabled: Bool
    var tunnel: any TunnelReconnectControlling
    var sleeper: any RecoverySleeping
    var now: @MainActor () -> Date

    @MainActor
    static func live(isEnabled: Bool) -> TunnelAutoReconnectEnvironment {
        TunnelAutoReconnectEnvironment(
            isEnabled: isEnabled,
            tunnel: TunneldManager.shared,
            sleeper: TaskRecoverySleeper(),
            now: { Date() }
        )
    }
}

/// Reopens the tunnel after it left running for a reason the user did not cause (a health
/// failure or a lost phone), until it is live again, the user stops it, or its budget runs out. Attempts go through `startTunnelAutomatically`, which opens only
/// the helper's unprivileged connection and never elevates.
@MainActor
final class TunnelAutoReconnector: ObservableObject {
    /// How often a reconnect held by a runtime rebuild looks again (PR 24 review round 2).
    static let runtimeChangeRecheckSeconds: TimeInterval = 5
    /// True from the loss until the tunnel is live again or the reconnect stops.
    @Published private(set) var isReconnecting = false
    /// The last failed attempt's error, shown under the Reconnecting notice; nil before
    /// the first attempt and after the reconnect ends.
    @Published private(set) var lastAttemptError: String?
    /// AUDIT-11: the limit the last reconnect stopped at, until the tunnel is live again or
    /// an explicit user action starts a new budget; nil otherwise.
    @Published private(set) var exhaustedLimit: TunnelAutoReconnectPolicy.BudgetLimit?

    private let environment: TunnelAutoReconnectEnvironment
    private var tunnel: any TunnelReconnectControlling { environment.tunnel }
    private var stateSubscription: AnyCancellable?
    private var previousState: TunnelState?
    private var visibleDeviceIDs: Set<String> = []
    private var wasRememberedDeviceVisible = false
    /// Why the next attempt may come early, if anything did since the last try.
    private enum VisibilityHint {
        /// usbmux or mobdev2 lists the remembered device again.
        case phoneVisible
        /// A `_remotepairing._tcp` advert appeared or changed. Its name cannot be tied to
        /// a UDID without the pairing record's altIRK, so it only says the phone may be back.
        case remotePairingAdvert

        var logText: String {
            switch self {
            case .phoneVisible: return "the phone is visible again"
            case .remotePairingAdvert: return "a RemotePairing advert appeared"
            }
        }
    }

    private var visibilityHint: VisibilityHint?
    private var phoneBecameVisible: Bool { visibilityHint != nil }
    /// Advert-only hints per reconnect: the first wakes at once, then one per window.
    private var advertHints = RemotePairingAdvertHintLimiter()
    private var lastTry = Date.distantPast
    private var failedAttempts = 0
    /// When the loss that began the current budget happened, and the attempts made since.
    private var budgetStartedAt: Date?
    private var budgetAttempts = 0
    /// When the tunnel last went live.
    private var liveSince: Date?
    /// An attempt is in flight; a sign of the phone now asks for one follow-up after it
    /// (live 2026-11-03 04:00:25: the fresh advert came 1 s before an attempt gave up).
    private var isAttempting = false
    private var followUpRequested = false
    private var task: Task<Void, Never>?
    /// Bumped by every start and cancel, so an ended loop never clears a newer one.
    private var runID: UInt64 = 0
    /// Set by `cancel()` (Quit): nothing re-arms afterwards (review 2026-11-03 issue 11).
    private var isShutDown = false
    private var controlSubscription: AnyCancellable?
    private let waiter = AutoReconnectWaiter()

    init(environment: TunnelAutoReconnectEnvironment) {
        self.environment = environment
        guard environment.isEnabled else { return }
        stateSubscription = environment.tunnel.lifecycleStatePublisher
            .sink { [weak self] state in self?.lifecycleStateChanged(to: state) }
        controlSubscription = environment.tunnel.reconnectControlChanges
            .sink { [weak self] in self?.controlChanged() }
    }

    /// Every device usbmux (USB or Network) or mobdev2 Bonjour lists right now.
    func noteVisibleDevices(_ deviceIDs: Set<String>) {
        visibleDeviceIDs = deviceIDs
        let visible = tunnel.reconnectDeviceId.map(deviceIDs.contains) ?? false
        defer { wasRememberedDeviceVisible = visible }
        guard task != nil, visible, !wasRememberedDeviceVisible else { return }
        visibilityHint = .phoneVisible
        if isAttempting { followUpRequested = true }
        waiter.signalReachable()
    }

    /// A RemotePairing advert appeared or changed (live 2026-11-03: it came back while
    /// usbmuxd listed nothing and the mobdev2 advert stayed the same, so only the retry
    /// timer tried). Only while reconnecting, and never sooner than `visibilitySpacing`
    /// after the last try, however often adverts arrive. Only the first advert per
    /// `RemotePairingAdvertHintLimiter.window` counts: the browser sees every Apple device
    /// on the LAN, so churn must not keep bypassing the retry backoff. It is not
    /// visibility: nothing here or in the device list treats it as the phone being reachable.
    func noteRemotePairingAdvert(_ news: RemotePairingAdvertNews = .appeared) {
        guard task != nil else { return }
        guard advertHints.admit(at: environment.now(), news: news) else { return }
        if visibilityHint == nil { visibilityHint = .remotePairingAdvert }
        if isAttempting { followUpRequested = true }
        waiter.signalReachable()
    }

    /// AUDIT-11: an explicit Start, Reconnect tunnel, Reapply location or Move starts a new
    /// budget (at once if a reconnect is running) and ends an exhausted one's notice.
    func resetBudgetForUserAction() {
        budgetStartedAt = task == nil ? nil : environment.now()
        budgetAttempts = 0
        exhaustedLimit = nil
    }

    /// Stop reconnecting for good (Quit). Stop Tunnel ends it through the lifecycle latch
    /// instead. A health failure during Quit's teardown must not re-arm it: its attempt
    /// would relaunch the helper Quit had just stopped.
    func cancel() {
        isShutDown = true
        stateSubscription = nil
        controlSubscription = nil
        guard let task else { return }
        task.cancel()
        runID &+= 1
        finish()
        Logger.info("[TunnelReconnect] Stopped: cancelled", category: .device)
    }

    /// The mode changed, Stop Tunnel was pressed (also one the state machine ignored, from
    /// idle), or the latch lifted (review 2026-11-03 issue 8): a reconnect the policy now
    /// refuses ends at once, so "Reconnecting…" never outlives it by a 5-30 s wait.
    private func controlChanged() {
        guard let task else { return }
        if case .stop(let refusal) = TunnelAutoReconnectPolicy.evaluate(inputs()) {
            noteStop(refusal)
            task.cancel()
            runID &+= 1
            finish()
            Logger.info("[TunnelReconnect] Stopped: \(refusal)", category: .device)
            return
        }
        waiter.signalReachable()
    }

    // The publisher reports a transition before the lifecycle state reads it (willSet):
    // only the delivered value is used here, and the loop evaluates after it settles.
    private func lifecycleStateChanged(to state: TunnelState) {
        let previous = previousState
        previousState = state
        let wasArmed = task != nil
        switch state {
        case .running:
            isReconnecting = false
            liveSince = environment.now()
            exhaustedLimit = nil
        case .error:
            guard case .running = previous else { break }
            if wasArmed {
                // Live again only briefly (the loop had not ended yet): start over.
                isReconnecting = true
                failedAttempts = 0
                lastTry = environment.now()
            } else {
                arm()
            }
        case .idle, .starting, .stopping:
            break
        }
        // Let a waiting loop look again (a Stop, a Start finishing, an adoption).
        if wasArmed { waiter.signalReachable() }
    }

    private func arm() {
        guard task == nil, !isShutDown else { return }
        // The facts that do not depend on the state that is still being written.
        // A new loss: the loop checks the budget, which may carry on a spent one.
        var facts = inputs(tunnel: .error(""))
        facts.secondsSinceLoss = 0
        facts.attemptsSinceLoss = 0
        let decision = TunnelAutoReconnectPolicy.evaluate(facts)
        guard case .stop(let refusal) = decision else {
            start()
            return
        }
        Logger.debug("[TunnelReconnect] Not reconnecting: \(refusal)", category: .device)
    }

    private func start() {
        runID &+= 1
        let id = runID
        let now = environment.now()
        // A tunnel live for a full minute (or no budget yet) begins a new budget; one that
        // came back only briefly carries on the spent one, so a flapping tunnel stays bounded.
        let liveLongEnough = liveSince.map {
            now.timeIntervalSince($0) >= TunnelAutoReconnectPolicy.stableResetInterval
        } ?? true
        if budgetStartedAt == nil || liveLongEnough {
            budgetStartedAt = now
            budgetAttempts = 0
        }
        exhaustedLimit = nil
        failedAttempts = 0
        lastTry = now
        visibilityHint = nil
        followUpRequested = false
        advertHints.reset()
        wasRememberedDeviceVisible = tunnel.reconnectDeviceId.map(visibleDeviceIDs.contains) ?? false
        waiter.discardPendingSignal()
        isReconnecting = true
        Logger.info("[TunnelReconnect] Tunnel lost without Stop; reconnecting automatically", category: .device)
        task = Task { @MainActor [weak self] in
            await self?.run(id: id)
        }
    }

    private func inputs(tunnel state: TunnelState? = nil) -> TunnelAutoReconnectPolicy.Inputs {
        TunnelAutoReconnectPolicy.Inputs(
            isEnabled: environment.isEnabled,
            mode: tunnel.preferredMode,
            isStoppedByUser: tunnel.isStoppedByUser,
            tunnel: state ?? tunnel.lifecycleState,
            deviceID: tunnel.reconnectDeviceId,
            phoneBecameVisible: phoneBecameVisible,
            secondsSinceLastTry: environment.now().timeIntervalSince(lastTry),
            failedAttempts: failedAttempts,
            followUpDue: followUpRequested && !isAttempting,
            secondsSinceLoss: budgetStartedAt.map { environment.now().timeIntervalSince($0) } ?? 0,
            attemptsSinceLoss: budgetAttempts,
            isRuntimeChanging: ManagedRuntimeChangeGate.isChanging
        )
    }

    private func run(id: UInt64) async {
        defer { if runID == id { finish() } }
        while !Task.isCancelled {
            switch TunnelAutoReconnectPolicy.evaluate(inputs()) {
            case .stop(let refusal):
                noteStop(refusal)
                Logger.info("[TunnelReconnect] Stopped: \(refusal)", category: .device)
                return
            case .busy(let seconds):
                guard await waiter.wait(timeout: seconds, sleeper: environment.sleeper) != .cancelled else { return }
            case .wait(let seconds):
                guard await waiter.wait(timeout: seconds, sleeper: environment.sleeper) != .cancelled else { return }
            case .attempt(let deviceID):
                let trigger = followUpRequested
                    ? "the phone showed up during the last attempt"
                    : visibilityHint?.logText ?? "retry timer"
                followUpRequested = false
                visibilityHint = nil
                waiter.discardPendingSignal()
                Logger.info(
                    "[TunnelReconnect] Attempt \(failedAttempts + 1) (\(trigger)) for "
                        + LogRedaction.redactingDeviceIdentifiers(deviceID),
                    category: .device
                )
                isAttempting = true
                budgetAttempts += 1
                await tunnel.startTunnelAutomatically(deviceId: deviceID)
                isAttempting = false
                guard !Task.isCancelled else { return }
                // State changes during the attempt are not news.
                waiter.discardPendingSignal()
                lastTry = environment.now()
                if case .running = tunnel.lifecycleState {
                    Logger.info("[TunnelReconnect] Reconnected; the tunnel is live", category: .device)
                    return
                }
                lastAttemptError = tunnel.lastError
                failedAttempts += 1
            }
        }
    }

    /// AUDIT-11: a reconnect that ran out of budget says so until the tunnel is live again.
    private func noteStop(_ refusal: TunnelAutoReconnectPolicy.Refusal) {
        guard case .budgetExhausted(let limit) = refusal else { return }
        exhaustedLimit = limit
        Logger.info("[TunnelReconnect] Gave up at the \(limit) limit after \(budgetAttempts) attempts",
                    category: .device)
    }

    private func finish() {
        task = nil
        isAttempting = false
        followUpRequested = false
        isReconnecting = false
        lastAttemptError = nil
        visibilityHint = nil
        waiter.discardPendingSignal()
    }
}
