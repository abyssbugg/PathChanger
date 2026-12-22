//
//  TunnelStateMachine.swift
//  PathChanger
//
//  Formal state machine for tunnel lifecycle management.
//  Centralizes all state transitions with validation, logging, and event emission.
//

import Foundation
import Combine

// MARK: - State Machine Events

/// Events that trigger state transitions in the tunnel state machine.
///
/// These events represent actions or conditions that can cause the tunnel
/// to change from one state to another.
///
/// ## Event Categories
///
/// - **User Actions**: Events triggered by user commands
/// - **System Events**: Events from the underlying tunnel process
/// - **Error Events**: Events indicating failure conditions
///
/// ## Example
///
/// ```swift
/// stateMachine.send(.startRequested(mode: .usb))
/// ```
enum TunnelEvent: Equatable, CustomStringConvertible {
    /// User or system requested tunnel start
    case startRequested(mode: TunnelMode)

    /// Tunnel process has been successfully launched
    case processLaunched(pid: Int32?)

    /// A process launched by PathChanger exited
    case processExited(pid: Int32)

    /// Tunnel has established connection (RSD parsed)
    case connectionEstablished(info: TunnelInfo)

    /// User or system requested tunnel stop
    case stopRequested

    /// Tunnel process has terminated gracefully
    case processStopped

    /// Process or connection failed
    case errorOccurred(String)

    /// Process health check failed
    case healthCheckFailed

    /// Recovery attempt completed
    case recoveryAttempted

    /// Timeout waiting for connection
    case connectionTimeout

    var description: String {
        switch self {
        case .startRequested(let mode):
            return "startRequested(\(mode.rawValue))"
        case .processLaunched(let pid):
            return "processLaunched(pid: \(pid?.description ?? "nil"))"
        case .processExited(let pid):
            return "processExited(pid: \(pid))"
        case .connectionEstablished(let info):
            return "connectionEstablished(\(info.rsdAddress):\(info.rsdPort))"
        case .stopRequested:
            return "stopRequested"
        case .processStopped:
            return "processStopped"
        case .errorOccurred(let message):
            return "errorOccurred(\(message.prefix(50))...)"
        case .healthCheckFailed:
            return "healthCheckFailed"
        case .recoveryAttempted:
            return "recoveryAttempted"
        case .connectionTimeout:
            return "connectionTimeout"
        }
    }

    // Required for Equatable with associated values
    static func == (lhs: TunnelEvent, rhs: TunnelEvent) -> Bool {
        switch (lhs, rhs) {
        case (.startRequested(let m1), .startRequested(let m2)):
            return m1 == m2
        case (.processLaunched(let p1), .processLaunched(let p2)):
            return p1 == p2
        case (.processExited(let p1), .processExited(let p2)):
            return p1 == p2
        case (.connectionEstablished(let i1), .connectionEstablished(let i2)):
            return i1 == i2
        case (.stopRequested, .stopRequested):
            return true
        case (.processStopped, .processStopped):
            return true
        case (.errorOccurred(let e1), .errorOccurred(let e2)):
            return e1 == e2
        case (.healthCheckFailed, .healthCheckFailed):
            return true
        case (.recoveryAttempted, .recoveryAttempted):
            return true
        case (.connectionTimeout, .connectionTimeout):
            return true
        default:
            return false
        }
    }
}

// MARK: - State Machine Context

/// Context data maintained by the state machine.
///
/// Contains all auxiliary state information needed for tunnel operations
/// that doesn't fit in the primary state enum.
struct TunnelContext: Equatable {
    /// Currently active tunnel mode
    var activeMode: TunnelMode?

    /// RSD connection information
    var tunnelInfo: TunnelInfo?

    /// Tracked process IDs
    var activeProcessIds: Set<Int32> = []

    /// Last error message
    var lastError: String?

    /// Retry count for auto-recovery
    var retryCount: Int = 0

    /// Maximum retries before giving up
    let maxRetries: Int = 3

    /// Whether recovery is in progress
    var isRecovering: Bool = false

    /// Timestamp of last state change
    var lastStateChangeTime: Date = .distantPast

    /// Human-readable status message
    var statusMessage: String?

    /// Reset context for a fresh start
    mutating func reset() {
        activeMode = nil
        tunnelInfo = nil
        activeProcessIds.removeAll()
        lastError = nil
        retryCount = 0
        isRecovering = false
        statusMessage = nil
    }

    /// Track a new process ID
    mutating func trackProcess(_ pid: Int32) {
        activeProcessIds.insert(pid)
    }

    /// Remove tracked process
    mutating func removeProcess(_ pid: Int32) {
        activeProcessIds.remove(pid)
    }
}

// MARK: - State Transition Result

/// Result of a state transition attempt.
enum TransitionResult {
    /// Transition succeeded
    case success(newState: TunnelState, actions: [TunnelAction])

    /// Transition was invalid from current state
    case invalidTransition(reason: String)

    /// Transition was ignored (e.g., duplicate event)
    case ignored
}

// MARK: - State Machine Actions

/// Side-effect actions to perform after state transitions.
///
/// These actions represent work that should be performed by the
/// TunneldManager after a state transition completes.
enum TunnelAction: Equatable, CustomStringConvertible {
    /// Launch tunnel process with specified mode
    case launchProcess(mode: TunnelMode)

    /// Terminate tracked processes
    case terminateProcesses

    /// Start health monitoring
    case startHealthMonitor

    /// Stop health monitoring
    case stopHealthMonitor

    /// Schedule recovery attempt
    case scheduleRecovery(delay: TimeInterval)

    /// Log state transition for debugging
    case logTransition(from: TunnelState, to: TunnelState, event: TunnelEvent)

    /// Notify observers of state change
    case notifyStateChange(state: TunnelState)

    /// Clean up resources
    case cleanupResources

    var description: String {
        switch self {
        case .launchProcess(let mode):
            return "launchProcess(\(mode.rawValue))"
        case .terminateProcesses:
            return "terminateProcesses"
        case .startHealthMonitor:
            return "startHealthMonitor"
        case .stopHealthMonitor:
            return "stopHealthMonitor"
        case .scheduleRecovery(let delay):
            return "scheduleRecovery(\(delay)s)"
        case .logTransition(let from, let to, let event):
            return "logTransition(\(from) -> \(to) on \(event))"
        case .notifyStateChange(let state):
            return "notifyStateChange(\(state))"
        case .cleanupResources:
            return "cleanupResources"
        }
    }
}

// MARK: - Tunnel State Machine

/// Formal state machine for tunnel lifecycle management.
///
/// `TunnelStateMachine` provides a centralized, validated approach to
/// tunnel state transitions. It ensures:
///
/// - **Validated transitions**: Only valid state changes are allowed
/// - **Event-driven**: All changes flow through discrete events
/// - **Action emission**: Side effects are explicitly defined
/// - **Testability**: Pure state transitions can be unit tested
///
/// ## Architecture
///
/// The state machine follows a reducer-style architecture:
///
/// ```
/// (State, Context, Event) -> (NewState, NewContext, [Actions])
/// ```
///
/// ## State Diagram
///
/// ```
/// ┌────────────────────────────────────────────────────┐
/// │                                                    │
/// ▼                                                    │
/// idle ─────────────────────┐                          │
///  │                        │                          │
///  │ startRequested         │                          │
///  ▼                        │                          │
/// starting ─────────────────┼──────────────────────────┤
///  │  │                     │                          │
///  │  │ errorOccurred/      │                          │
///  │  │ connectionTimeout   │                          │
///  │  ▼                     │                          │
///  │ error ─────────────────┼──────────────────────────┤
///  │  │                     │ stopRequested            │
///  │  │ recoveryAttempted   │                          │
///  │  └────► starting       │                          │
///  │                        │                          │
///  │ processLaunched +      │                          │
///  │ connectionEstablished  │                          │
///  ▼                        │                          │
/// running ──────────────────┤                          │
///  │  │                     │                          │
///  │  │ healthCheckFailed/  │                          │
///  │  │ errorOccurred       │                          │
///  │  ▼                     │                          │
///  │ error ─► recovery      │                          │
///  │                        │                          │
///  │ stopRequested          │                          │
///  ▼                        ▼                          │
/// stopping ─────────────────┤                          │
///  │                        │                          │
///  │ processStopped         │                          │
///  └────────────────────────┴──────────────────────────┘
/// ```
///
/// ## Usage
///
/// ```swift
/// let stateMachine = TunnelStateMachine()
///
/// // Attempt a state transition
/// let result = stateMachine.send(.startRequested(mode: .usb))
///
/// switch result {
/// case .success(let newState, let actions):
///     // Perform actions
///     for action in actions {
///         await performAction(action)
///     }
/// case .invalidTransition(let reason):
///     print("Cannot transition: \(reason)")
/// case .ignored:
///     // Event was a no-op
///     break
/// }
/// ```
@MainActor
final class TunnelStateMachine: ObservableObject {

    // MARK: - Published State

    /// Current tunnel state
    @Published private(set) var state: TunnelState = .idle

    /// State context with additional data
    @Published private(set) var context: TunnelContext = TunnelContext()

    // MARK: - Event History (for debugging)

    /// Recent events for debugging (circular buffer)
    private var eventHistory: [TunnelEvent] = []
    private let maxHistorySize = 50

    /// Recent transitions for debugging
    private var transitionHistory: [(from: TunnelState, to: TunnelState, event: TunnelEvent)] = []

    // MARK: - Callbacks

    /// Callback for performing actions
    var actionHandler: ((TunnelAction) async -> Void)?

    // MARK: - Configuration

    /// Debounce interval for rapid state changes
    private var debounceInterval: TimeInterval = 0.3

    /// Serial chain for action execution: every `send` appends its actions after the
    /// previous batch, so side effects run FIFO instead of in unordered Tasks.
    private var actionChain: Task<Void, Never>?
    /// All in-flight action tasks in the current generation so `reset()` cancels every
    /// link in the chain, not just the tail task (BL-017 / AUDIT-14).
    private var pendingActionTasks: [UUID: Task<Void, Never>] = [:]
    private var resetGeneration: UInt64 = 0

    #if DEBUG
    /// Test mode flag to disable debouncing
    var testModeEnabled: Bool = false
    #endif

    // MARK: - Initialization

    init() {
        Logger.debug("[StateMachine] Initialized in state: \(state)", category: .device)
    }

    // MARK: - Public API

    /// Send an event to the state machine.
    ///
    /// This is the primary interface for triggering state transitions.
    /// The state machine will validate the transition and return the result.
    ///
    /// - Parameter event: The event to process
    /// - Returns: Result of the transition attempt
    @discardableResult
    func send(_ event: TunnelEvent) -> TransitionResult {
        // Record event in history
        recordEvent(event)

        // Check debounce (skipped in test mode)
        let now = Date()
        #if DEBUG
        let shouldDebounce = !testModeEnabled
        #else
        let shouldDebounce = true
        #endif

        if shouldDebounce && now.timeIntervalSince(context.lastStateChangeTime) < debounceInterval {
            // Allow critical events through debounce
            let isCriticalEvent: Bool
            switch event {
            case .stopRequested, .processStopped, .processExited, .processLaunched, .connectionEstablished, .startRequested:
                // Facts about a real process/connection — and an explicit user Start —
                // are never dropped: processLaunched follows startRequested within
                // milliseconds (live 2026-11-01 the tunnel PID was lost: "PID: unknown"),
                // adopting an already-open helper connection sends connectionEstablished
                // right behind it, and a Start right after processStopped (Stop then
                // Start inside 300 ms) must not be debounced into a no-op. Invalid
                // starts are still rejected by the transition table itself.
                isCriticalEvent = true
            default:
                isCriticalEvent = false
            }

            if !isCriticalEvent && !isErrorEvent(event) {
                Logger.debug("[StateMachine] Event debounced: \(event)", category: .device)
                return .ignored
            }
        }

        // Calculate transition
        let result = transition(from: state, event: event)

        switch result {
        case .success(let newState, let actions):
            // Update context timestamp before publishing state so synchronous `$state`
            // subscribers observe consistent context (BL-017 / AUDIT-14).
            let oldState = state
            context.lastStateChangeTime = now
            state = newState

            // Record transition
            recordTransition(from: oldState, to: newState, event: event)

            // Log transition
            Logger.info("[StateMachine] \(oldState) -> \(newState) on \(event)", category: .device)

            // Execute actions strictly after every earlier batch: unordered Tasks let
            // a later transition's terminate/cleanup overtake an earlier launch.
            let previous = actionChain
            let generation = resetGeneration
            let taskID = UUID()
            let task = Task { [weak self] in
                defer { self?.pendingActionTasks.removeValue(forKey: taskID) }
                await previous?.value
                guard let self, !Task.isCancelled, self.resetGeneration == generation else { return }
                for action in actions {
                    guard !Task.isCancelled, self.resetGeneration == generation else { return }
                    await self.performAction(action)
                }
            }
            pendingActionTasks[taskID] = task
            actionChain = task

            return result

        case .invalidTransition(let reason):
            Logger.debug("[StateMachine] Invalid transition: \(event) from \(state) - \(reason)", category: .device)
            return result

        case .ignored:
            return result
        }
    }

    /// Get current state for external queries
    var currentState: TunnelState {
        state
    }

    /// Get current context for external queries
    var currentContext: TunnelContext {
        context
    }

    /// Check if tunnel is active
    var isActive: Bool {
        state.isActive
    }

    /// Check if tunnel is in transition
    var isTransitioning: Bool {
        state.isTransitioning
    }

    /// Get last error message
    var lastError: String? {
        context.lastError
    }

    /// Get status message
    var statusMessage: String? {
        context.statusMessage
    }

    /// Reset to initial state (for testing or recovery)
    func reset() {
        resetGeneration &+= 1
        for task in pendingActionTasks.values {
            task.cancel()
        }
        pendingActionTasks.removeAll()
        actionChain?.cancel()
        actionChain = nil
        context.reset()
        eventHistory.removeAll()
        transitionHistory.removeAll()
        state = .idle
        Logger.debug("[StateMachine] Reset to initial state", category: .device)
    }

    // MARK: - State Transition Logic

    /// Core transition function.
    ///
    /// This is a pure function that determines the next state and actions
    /// based on the current state and incoming event.
    private func transition(from currentState: TunnelState, event: TunnelEvent) -> TransitionResult {
        switch (currentState, event) {

        // MARK: From Idle
        case (.idle, .startRequested(let mode)):
            context.activeMode = mode
            context.statusMessage = String(format: L10n.text("tunnel.sm.starting", "Starting %@ tunnel..."), mode.rawValue)
            return .success(
                newState: .starting,
                actions: [
                    .logTransition(from: .idle, to: .starting, event: event),
                    .notifyStateChange(state: .starting),
                    .launchProcess(mode: mode)
                ]
            )

        // MARK: From Starting
        case (.starting, .processLaunched(let pid)):
            if let pid = pid {
                context.trackProcess(pid)
            }
            context.statusMessage = L10n.text("tunnel.sm.launched", "Process launched, establishing connection...")
            // Stay in starting until connection is established
            return .success(newState: .starting, actions: [])

        case (.starting, .processExited(let pid)):
            context.removeProcess(pid)
            context.isRecovering = false
            let message = "Tunnel process exited"
            context.lastError = message
            context.statusMessage = message
            return .success(
                newState: .error(message),
                actions: [
                    .notifyStateChange(state: .error(message)),
                    .cleanupResources
                ]
            )

        case (.starting, .connectionEstablished(let info)):
            context.tunnelInfo = info
            context.statusMessage = String(format: L10n.text("tunnel.sm.active", "%@ active (RSD: %@:%@)"), context.activeMode?.rawValue ?? L10n.text("tunnel.sm.tunnel", "Tunnel"), "\(info.rsdAddress)", "\(info.rsdPort)")
            context.retryCount = 0
            context.isRecovering = false
            // The tunnel is up, so the previous failure is no longer current.
            // A start from `.error` keeps `lastError` visible across the whole
            // restart (defect 10); this is the one place that clears it, so the
            // UI shows the old failure until the start actually succeeds.
            context.lastError = nil
            return .success(
                newState: .running,
                actions: [
                    .logTransition(from: .starting, to: .running, event: event),
                    .notifyStateChange(state: .running),
                    .startHealthMonitor
                ]
            )

        case (.starting, .errorOccurred(let message)):
            context.lastError = message
            context.isRecovering = false
            context.statusMessage = String(format: L10n.text("tunnel.sm.failed", "Failed: %@"), "\(message)")
            return .success(
                newState: .error(message),
                actions: [
                    .logTransition(from: .starting, to: .error(message), event: event),
                    .notifyStateChange(state: .error(message)), .stopHealthMonitor,
                    // Tunnel launch is privileged and must follow an explicit user action.
                    // Automatic recovery only moved `.error` back to `.starting`; the
                    // launchProcess action cannot elevate, so the UI stayed in a permanent
                    // Connecting loop with no process behind it.
                    .cleanupResources
                ]
            )

        case (.starting, .connectionTimeout):
            let message = "Connection timeout"
            context.lastError = message
            context.isRecovering = false
            context.statusMessage = message
            return .success(
                newState: .error(message),
                actions: [
                    .logTransition(from: .starting, to: .error(message), event: event),
                    .notifyStateChange(state: .error(message)),
                    .terminateProcesses,
                    .cleanupResources
                ]
            )

        case (.starting, .stopRequested):
            context.statusMessage = L10n.text("tunnel.sm.stopping", "Stopping...")
            return .success(
                newState: .stopping,
                actions: [
                    .logTransition(from: .starting, to: .stopping, event: event),
                    .stopHealthMonitor,
                    .terminateProcesses,
                    .notifyStateChange(state: .stopping)
                ]
            )

        // MARK: From Running
        case (.running, .stopRequested):
            context.statusMessage = L10n.text("tunnel.sm.stoppingTunnel", "Stopping tunnel...")
            return .success(
                newState: .stopping,
                actions: [
                    .logTransition(from: .running, to: .stopping, event: event),
                    .stopHealthMonitor,
                    .terminateProcesses,
                    .notifyStateChange(state: .stopping)
                ]
            )

        case (.running, .healthCheckFailed):
            let message = "Health check failed"
            context.lastError = message
            // No recovery is scheduled from here (privileged relaunch needs an explicit
            // user action), so nothing is "recovering": the flag must not claim one.
            context.isRecovering = false
            context.statusMessage = message
            return .success(
                newState: .error(message),
                actions: [
                    .logTransition(from: .running, to: .error(message), event: event),
                    .notifyStateChange(state: .error(message)),
                    .stopHealthMonitor,
                    // Tunnel launch is privileged and may only follow an explicit user
                    // action. Scheduling recovery here moved the state to `.starting`
                    // without launching a process (the action handler intentionally cannot
                    // elevate), leaving the UI stuck at "Connecting…". Stay in an honest
                    // error state and let the user choose when to restart.
                    .cleanupResources
                ]
            )

        case (.running, .processExited(let pid)):
            context.removeProcess(pid)
            context.isRecovering = false
            let message = "Tunnel process exited"
            context.lastError = message
            context.statusMessage = message
            return .success(
                newState: .error(message),
                actions: [
                    .notifyStateChange(state: .error(message)),
                    .stopHealthMonitor,
                    .cleanupResources
                ]
            )

        case (.running, .errorOccurred(let message)):
            context.lastError = message
            context.statusMessage = String(format: L10n.text("tunnel.sm.error", "Error: %@"), "\(message)")
            context.isRecovering = false
            return .success(
                newState: .error(message),
                actions: [
                    .logTransition(from: .running, to: .error(message), event: event),
                    .notifyStateChange(state: .error(message)),
                    .stopHealthMonitor,
                    // Launching the tunnel requires an explicit privileged action from the
                    // user. Scheduling recovery here can move the UI back to `.starting`
                    // without a real launch, creating a persistent "Connecting…" loop.
                    .cleanupResources
                ]
            )

        // MARK: From Stopping
        case (.stopping, .processStopped):
            context.reset()
            context.statusMessage = L10n.text("tunnel.sm.stopped", "Tunnel stopped")
            return .success(
                newState: .idle,
                actions: [
                    .logTransition(from: .stopping, to: .idle, event: event),
                    .notifyStateChange(state: .idle),
                    .cleanupResources
                ]
            )

        // MARK: From Error
        case (.error, .stopRequested):
            context.statusMessage = L10n.text("tunnel.sm.stopping", "Stopping...")
            context.isRecovering = false
            return .success(
                newState: .stopping,
                actions: [
                    .stopHealthMonitor,
                    .terminateProcesses,
                    .notifyStateChange(state: .stopping)
                ]
            )

        case (.error, .recoveryAttempted):
            guard shouldAttemptRecovery() else {
                return .invalidTransition(reason: "Max retries exceeded")
            }
            context.retryCount += 1
            context.statusMessage = String(format: L10n.text("tunnel.sm.recovering", "Attempting recovery (%@/%@)..."), "\(context.retryCount)", "\(context.maxRetries)")
            let mode = context.activeMode ?? .wifi
            return .success(
                newState: .starting,
                actions: [
                    .logTransition(from: .error(""), to: .starting, event: event),
                    .notifyStateChange(state: .starting),
                    .launchProcess(mode: mode)
                ]
            )

        case (.error, .processStopped):
            context.reset()
            context.statusMessage = L10n.text("tunnel.sm.stoppedAfterError", "Tunnel stopped after error")
            return .success(
                newState: .idle,
                actions: [
                    .notifyStateChange(state: .idle),
                    .cleanupResources
                ]
            )

        // A user asking to start again from `.error` (defect 10, Wi-Fi injection
        // repair Stage 2). Without this case the pair fell through to `default:`
        // and returned `.invalidTransition`, so the only ways out of `.error`
        // were stop or the bounded recovery path — the start-from-error
        // dead-end.
        //
        // This is stop -> idle -> start collapsed into one transition: leftover
        // processes are terminated before the new one is launched. It is
        // deliberately NOT `.recoveryAttempted`: it is user-initiated, so it is
        // not bounded by the retry budget, and it never fires on its own.
        // Automatic relaunch from `.error` is what produced the permanent
        // "Connecting..." loop, so nothing here may be triggered without an
        // explicit user action.
        //
        // `context.lastError` is deliberately left in place: the failure stays
        // visible while the restart is in flight and is cleared only once the
        // connection is established.
        case (.error, .startRequested(let mode)):
            let previousError = context.lastError
            context.activeMode = mode
            context.retryCount = 0
            context.isRecovering = false
            context.statusMessage = String(format: L10n.text("tunnel.sm.starting", "Starting %@ tunnel..."), mode.rawValue)
            return .success(
                newState: .starting,
                actions: [
                    .logTransition(from: .error(previousError ?? ""), to: .starting, event: event),
                    .terminateProcesses,
                    .notifyStateChange(state: .starting),
                    .launchProcess(mode: mode)
                ]
            )

        // MARK: Invalid/Ignored Transitions
        case (.idle, .stopRequested),
             (.idle, .processStopped):
            return .ignored

        case (.running, .startRequested):
            return .invalidTransition(reason: "Cannot start while already running")

        case (.starting, .startRequested):
            return .invalidTransition(reason: "Cannot start while starting")

        case (.stopping, .startRequested):
            return .invalidTransition(reason: "Cannot start while stopping")

        default:
            return .invalidTransition(reason: "Unhandled transition: \(currentState) + \(event)")
        }
    }

    // MARK: - Helper Methods

    private func isErrorEvent(_ event: TunnelEvent) -> Bool {
        switch event {
        case .errorOccurred, .healthCheckFailed, .connectionTimeout:
            return true
        default:
            return false
        }
    }

    private func shouldAttemptRecovery() -> Bool {
        context.retryCount < context.maxRetries
    }

    private func recoveryDelay() -> TimeInterval {
        // Exponential backoff: 1s, 2s, 4s
        pow(2.0, Double(context.retryCount))
    }

    private func recordEvent(_ event: TunnelEvent) {
        eventHistory.append(event)
        if eventHistory.count > maxHistorySize {
            eventHistory.removeFirst()
        }
    }

    private func recordTransition(from: TunnelState, to: TunnelState, event: TunnelEvent) {
        transitionHistory.append((from: from, to: to, event: event))
        if transitionHistory.count > maxHistorySize {
            transitionHistory.removeFirst()
        }
    }

    private func performAction(_ action: TunnelAction) async {
        Logger.debug("[StateMachine] Performing action: \(action)", category: .device)
        await actionHandler?(action)
    }
}

// MARK: - Debug Description

extension TunnelStateMachine: CustomDebugStringConvertible {
    nonisolated var debugDescription: String {
        // Use a simple description since we can't access MainActor properties synchronously
        "TunnelStateMachine"
    }
}

// MARK: - State Machine Testing Support

#if DEBUG
extension TunnelStateMachine {
    /// Get event history for testing
    var testEventHistory: [TunnelEvent] {
        eventHistory
    }

    /// Get transition history for testing
    var testTransitionHistory: [(from: TunnelState, to: TunnelState, event: TunnelEvent)] {
        transitionHistory
    }

    /// Force set state for testing (bypasses validation)
    func testSetState(_ newState: TunnelState) {
        state = newState
    }

    /// Force set context for testing
    func testSetContext(_ newContext: TunnelContext) {
        context = newContext
    }
}
#endif

// MARK: - Quit teardown (moved from PathChangerApp.swift)

enum TunnelQuitStopResult: Equatable, Sendable {
    case stopped
    case failed(String)
}

/// Tunnel teardown used by the quit flow. `TunneldManager.shared` is the only
/// production conformer; tests substitute a fake.
@MainActor
protocol TunnelQuitControlling: AnyObject {
    /// Stops the tunnel and returns only after its process has exited.
    func stopTunnelForQuit() async -> TunnelQuitStopResult
    /// Keeps the tunnel running past app exit for a preserved location session.
    func retainTunnelForPreservedLocation()
    /// The close Stop Tunnel started for `deviceId`; true once the helper confirmed it.
    func pendingHelperStop(for deviceId: String) -> Task<Bool, Never>?
    /// An explicit user action (Reconnect, or a Move while Stop's latch is not set) lifts a previous Stop's block.
    func resumeLocationCommands(for deviceId: String)
    /// G5 H6/D5: one user Retry Disconnect for Stop's held connection; the outcome after it, or nil
    /// when this controller has no Stop outcome to retry. Never clears Stop's latch.
    func retryStopDisconnectForHeldLocation() async -> StopDisconnectStatus?
    /// D6: what Stop's (or the last Retry's) disconnect established; nil when this controller has none.
    var stopDisconnectOutcome: StopDisconnectStatus? { get }
}

extension TunnelQuitControlling {
    func retryStopDisconnectForHeldLocation() async -> StopDisconnectStatus? { nil }
    var stopDisconnectOutcome: StopDisconnectStatus? { nil }
}

extension TunneldManager {
    var isStopDisconnectUnconfirmed: Bool { stopDisconnect?.isUnconfirmed ?? false }
    var stopDisconnectOutcome: StopDisconnectStatus? { stopDisconnect }

    func retryStopDisconnectForHeldLocation() async -> StopDisconnectStatus? {
        await retryStopDisconnect()
        return stopDisconnect
    }
}
