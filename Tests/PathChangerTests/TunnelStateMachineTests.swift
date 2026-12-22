//
//  TunnelStateMachineTests.swift
//  PathChangerTests
//
//  Tests for formal tunnel state machine with validated transitions.
//

import XCTest
@testable import PathChanger

@MainActor
final class TunnelStateMachineTests: XCTestCase {

    var stateMachine: TunnelStateMachine!
    var recordedActions: [TunnelAction] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        stateMachine = TunnelStateMachine()
        stateMachine.testModeEnabled = true  // Disable debouncing for tests
        recordedActions = []

        // Set up action handler to record actions
        stateMachine.actionHandler = { [weak self] action in
            self?.recordedActions.append(action)
        }
    }

    override func tearDownWithError() throws {
        stateMachine = nil
        recordedActions = []
        try super.tearDownWithError()
    }

    // MARK: - Initial State Tests

    func testProcessLaunchedIsNeverDebounced() {
        // Live 2026-11-01: processLaunched arrived within 0.3 s of startRequested,
        // was dropped, and the tunnel PID showed "unknown" from then on.
        stateMachine.testModeEnabled = false
        defer { stateMachine.testModeEnabled = true }

        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.processLaunched(pid: 4242))

        XCTAssertTrue(stateMachine.currentContext.activeProcessIds.contains(4242))
    }

    func testConnectionEstablishedIsNeverDebounced() {
        // Adopting an already-open helper connection sends startRequested,
        // processLaunched and connectionEstablished back to back.
        stateMachine.testModeEnabled = false
        defer { stateMachine.testModeEnabled = true }
        let info = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: "00000000-0000000000000002"
        )

        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.processLaunched(pid: 4242))
        stateMachine.send(.connectionEstablished(info: info))

        XCTAssertEqual(stateMachine.currentState, .running)
    }

    func testStartRequestedIsNeverDebounced() {
        // Stop then Start inside the 300 ms debounce window: the Start is an explicit
        // user action and must reach the transition table, not be dropped into a
        // no-op that leaves the tunnel stopped.
        stateMachine.testModeEnabled = false
        defer { stateMachine.testModeEnabled = true }
        let info = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .usb, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: "00000000-0000000000000002"
        )

        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.processLaunched(pid: 4242))
        stateMachine.send(.connectionEstablished(info: info))
        stateMachine.send(.stopRequested)
        stateMachine.send(.processStopped)
        XCTAssertEqual(stateMachine.currentState, .idle)

        // All of the above landed inside one debounce window; this Start must still
        // transition .idle -> .starting.
        stateMachine.send(.startRequested(mode: .wifi))
        XCTAssertEqual(stateMachine.currentState, .starting)
    }

    func testStartingProcessExitedRunsCleanupResources() {
        // A tunnel process that dies during startup must run the same resource
        // cleanup as every other terminal path, not leak timers/handlers.
        stateMachine.send(.startRequested(mode: .usb))
        XCTAssertEqual(stateMachine.currentState, .starting)

        let result = stateMachine.send(.processExited(pid: 4242))

        guard case .success(_, let actions) = result else {
            XCTFail("Expected a successful transition to error")
            return
        }
        XCTAssertTrue(actions.contains(.cleanupResources))
        XCTAssertFalse(stateMachine.currentContext.isRecovering)
    }

    func testInitialStateIsIdle() {
        XCTAssertEqual(stateMachine.currentState, .idle)
        XCTAssertFalse(stateMachine.isActive)
        XCTAssertFalse(stateMachine.isTransitioning)
    }

    func testInitialContextIsEmpty() {
        let context = stateMachine.currentContext
        XCTAssertNil(context.activeMode)
        XCTAssertNil(context.tunnelInfo)
        XCTAssertTrue(context.activeProcessIds.isEmpty)
        XCTAssertNil(context.lastError)
        XCTAssertEqual(context.retryCount, 0)
    }

    // MARK: - Idle State Transitions

    func testIdleToStartingOnStartRequested() {
        let result = stateMachine.send(.startRequested(mode: .usb))

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .starting)
            XCTAssertEqual(stateMachine.currentState, .starting)
            XCTAssertTrue(stateMachine.isTransitioning)

            // Check actions include launch
            XCTAssertTrue(actions.contains(where: {
                if case .launchProcess(let mode) = $0 { return mode == .usb }
                return false
            }))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testIdleIgnoresStopRequested() {
        let result = stateMachine.send(.stopRequested)

        if case .ignored = result {
            XCTAssertEqual(stateMachine.currentState, .idle)
        } else {
            XCTFail("Expected ignored result")
        }
    }

    func testIdleIgnoresProcessStopped() {
        let result = stateMachine.send(.processStopped)

        if case .ignored = result {
            XCTAssertEqual(stateMachine.currentState, .idle)
        } else {
            XCTFail("Expected ignored result")
        }
    }

    // MARK: - Starting State Transitions

    func testStartingTracksProcessOnLaunched() {
        stateMachine.send(.startRequested(mode: .wifi))

        let result = stateMachine.send(.processLaunched(pid: 12345))

        if case .success(let newState, let actions) = result {
            // Still starting until connection established
            XCTAssertEqual(newState, .starting)
            XCTAssertTrue(stateMachine.currentContext.activeProcessIds.contains(12345))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingUntracksExactExitedProcess() {
        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.processLaunched(pid: 12345))

        let result = stateMachine.send(.processExited(pid: 12345))

        if case .success(let newState, _) = result {
            XCTAssertEqual(newState, .error("Tunnel process exited"))
            XCTAssertFalse(stateMachine.currentContext.activeProcessIds.contains(12345))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingToRunningOnConnectionEstablished() {
        stateMachine.send(.startRequested(mode: .usb))

        let tunnelInfo = TunnelInfo(
            rsdAddress: "192.0.2.100",
            rsdPort: 55000,
            mode: .usb,
            interface: "en0",
            processId: 12345
        )

        let result = stateMachine.send(.connectionEstablished(info: tunnelInfo))

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .running)
            XCTAssertEqual(stateMachine.currentContext.tunnelInfo, tunnelInfo)
            XCTAssertTrue(actions.contains(.startHealthMonitor))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingToErrorOnErrorOccurred() {
        stateMachine.send(.startRequested(mode: .wifi))

        let result = stateMachine.send(.errorOccurred("Device not found"))

        if case .success(let newState, let actions) = result {
            if case .error(let message) = newState {
                XCTAssertEqual(message, "Device not found")
                XCTAssertEqual(stateMachine.lastError, "Device not found")
            } else {
                XCTFail("Expected error state")
            }
            XCTAssertFalse(actions.contains(where: {
                if case .scheduleRecovery = $0 { return true }
                return false
            }))
            XCTAssertTrue(actions.contains(.cleanupResources))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingToErrorOnConnectionTimeout() {
        stateMachine.send(.startRequested(mode: .wifi))

        let result = stateMachine.send(.connectionTimeout)

        if case .success(let newState, let actions) = result {
            if case .error(let message) = newState {
                XCTAssertEqual(message, "Connection timeout")
            } else {
                XCTFail("Expected error state")
            }
            // Should terminate processes on timeout
            XCTAssertTrue(actions.contains(.terminateProcesses))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingToStoppingOnStopRequested() {
        stateMachine.send(.startRequested(mode: .usb))

        let result = stateMachine.send(.stopRequested)

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .stopping)
            XCTAssertTrue(actions.contains(.terminateProcesses))
            XCTAssertTrue(actions.contains(.stopHealthMonitor))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStartingRejectsDoubleStart() {
        stateMachine.send(.startRequested(mode: .usb))

        let result = stateMachine.send(.startRequested(mode: .wifi))

        if case .invalidTransition(let reason) = result {
            XCTAssertTrue(reason.contains("start"))
        } else {
            XCTFail("Expected invalid transition")
        }
    }

    // MARK: - Running State Transitions

    func testRunningToStoppingOnStopRequested() {
        // Set up running state
        stateMachine.send(.startRequested(mode: .usb))
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))

        let result = stateMachine.send(.stopRequested)

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .stopping)
            XCTAssertTrue(actions.contains(.terminateProcesses))
            XCTAssertTrue(actions.contains(.stopHealthMonitor))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testRunningToErrorOnHealthCheckFailed() {
        // Set up running state
        stateMachine.send(.startRequested(mode: .usb))
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))

        let result = stateMachine.send(.healthCheckFailed)

        if case .success(let newState, let actions) = result {
            if case .error = newState {
                // No recovery is scheduled from a health failure (privileged relaunch
                // needs an explicit user action), so nothing is "recovering": the flag
                // must not claim a retry loop that does not exist.
                XCTAssertFalse(stateMachine.currentContext.isRecovering)
            } else {
                XCTFail("Expected error state")
            }
            // Tunnel startup is privileged and may only follow an explicit user action.
            // A background health check must leave the manager in an honest error state,
            // not schedule a fake recovery that transitions to `.starting` without
            // launching anything (and without permission to raise an admin prompt).
            XCTAssertFalse(actions.contains(where: {
                if case .scheduleRecovery = $0 { return true }
                return false
            }))
            XCTAssertTrue(actions.contains(.cleanupResources))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testRunningToErrorOnErrorOccurredDoesNotScheduleRecovery() {
        // Set up running state
        stateMachine.send(.startRequested(mode: .usb))
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))

        let result = stateMachine.send(.errorOccurred("Lost tunnel connectivity"))

        if case .success(let newState, let actions) = result {
            if case .error(let message) = newState {
                XCTAssertEqual(message, "Lost tunnel connectivity")
            } else {
                XCTFail("Expected error state")
            }
            XCTAssertFalse(actions.contains(where: {
                if case .scheduleRecovery = $0 { return true }
                return false
            }))
            XCTAssertTrue(actions.contains(.cleanupResources))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testRunningRejectsStartRequest() {
        // Set up running state
        stateMachine.send(.startRequested(mode: .usb))
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))

        let result = stateMachine.send(.startRequested(mode: .wifi))

        if case .invalidTransition(let reason) = result {
            XCTAssertTrue(reason.contains("running"))
        } else {
            XCTFail("Expected invalid transition")
        }
    }

    // MARK: - Stopping State Transitions

    func testStoppingToIdleOnProcessStopped() {
        // Set up stopping state
        stateMachine.send(.startRequested(mode: .usb))
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))
        stateMachine.send(.stopRequested)

        let result = stateMachine.send(.processStopped)

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .idle)
            XCTAssertNil(stateMachine.currentContext.activeMode)
            XCTAssertNil(stateMachine.currentContext.tunnelInfo)
            XCTAssertTrue(actions.contains(.cleanupResources))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testStoppingRejectsStartRequest() {
        // Set up stopping state
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.stopRequested)

        let result = stateMachine.send(.startRequested(mode: .wifi))

        if case .invalidTransition(let reason) = result {
            XCTAssertTrue(reason.contains("stopping"))
        } else {
            XCTFail("Expected invalid transition")
        }
    }

    // MARK: - Error State Transitions

    func testErrorToStartingOnRecoveryAttempted() {
        // Set up error state
        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.errorOccurred("Connection failed"))

        let result = stateMachine.send(.recoveryAttempted)

        if case .success(let newState, let actions) = result {
            XCTAssertEqual(newState, .starting)
            XCTAssertEqual(stateMachine.currentContext.retryCount, 1)
            XCTAssertTrue(actions.contains(where: {
                if case .launchProcess(let mode) = $0 { return mode == .wifi }
                return false
            }))
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testErrorExhaustsRetries() {
        stateMachine.send(.startRequested(mode: .usb))

        // Retry until exhausted (maxRetries = 3, so we can retry 3 times)
        // Attempt 0: fail
        stateMachine.send(.errorOccurred("Failure 0"))
        stateMachine.send(.recoveryAttempted) // retryCount = 1

        // Attempt 1: fail
        stateMachine.send(.errorOccurred("Failure 1"))
        stateMachine.send(.recoveryAttempted) // retryCount = 2

        // Attempt 2: fail
        stateMachine.send(.errorOccurred("Failure 2"))
        stateMachine.send(.recoveryAttempted) // retryCount = 3

        // Attempt 3: fail - this should be the last allowed retry
        stateMachine.send(.errorOccurred("Failure 3"))

        // Fourth recovery should fail since retryCount (3) >= maxRetries (3)
        let result = stateMachine.send(.recoveryAttempted)

        if case .invalidTransition(let reason) = result {
            XCTAssertTrue(reason.contains("retries"))
        } else {
            XCTFail("Expected invalid transition after max retries")
        }
    }

    func testErrorToStoppingOnStopRequested() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.errorOccurred("Test error"))

        let result = stateMachine.send(.stopRequested)

        if case .success(let newState, _) = result {
            XCTAssertEqual(newState, .stopping)
            XCTAssertFalse(stateMachine.currentContext.isRecovering)
        } else {
            XCTFail("Expected success transition")
        }
    }

    func testErrorToIdleOnProcessStopped() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.errorOccurred("Test error"))

        let result = stateMachine.send(.processStopped)

        if case .success(let newState, _) = result {
            XCTAssertEqual(newState, .idle)
        } else {
            XCTFail("Expected success transition")
        }
    }

    // MARK: - Start from Error (defect 10, Wi-Fi injection repair Stage 2)

    /// A user asking to start again while the tunnel sits in `.error` must be
    /// honoured. Before the fix the pair fell through to `default:` and returned
    /// `.invalidTransition`, so the only ways out of `.error` were stop or the
    /// bounded recovery path — the documented start-from-error dead-end.
    ///
    /// The transition carries the stop half of stop -> idle -> start: leftover
    /// processes are terminated before a new one is launched. It stays
    /// user-initiated; it must not become an automatic retry (auto-recovery from
    /// `.error` once produced a permanent "Connecting..." loop).
    func testStartRequestedFromErrorIsAcceptedViaStopIdleStart() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.errorOccurred("Device not found"))
        XCTAssertEqual(stateMachine.currentState, .error("Device not found"))

        let result = stateMachine.send(.startRequested(mode: .usb))

        guard case .success(let newState, let actions) = result else {
            return XCTFail("A start requested from .error must be accepted, got \(result)")
        }
        XCTAssertEqual(newState, .starting)
        XCTAssertEqual(stateMachine.currentState, .starting)
        XCTAssertTrue(actions.contains(.terminateProcesses),
                      "the stop half of stop -> idle -> start must clear leftover processes")
        XCTAssertTrue(actions.contains(.launchProcess(mode: .usb)),
                      "the start half must launch the requested mode")
    }

    /// The retry budget belongs to automatic recovery, not to the user. An
    /// explicit start from `.error` is accepted even once recovery is exhausted,
    /// which is what distinguishes it from `.recoveryAttempted`.
    func testStartRequestedFromErrorIsAcceptedEvenAfterRecoveryIsExhausted() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.errorOccurred("Device not found"))

        var exhausted = false
        for _ in 0..<10 {
            if case .invalidTransition = stateMachine.send(.recoveryAttempted) {
                exhausted = true
                break
            }
            stateMachine.send(.errorOccurred("Device not found"))
        }
        XCTAssertTrue(exhausted, "the recovery budget should run out")
        XCTAssertEqual(stateMachine.currentState, .error("Device not found"))

        guard case .success(let newState, _) = stateMachine.send(.startRequested(mode: .usb)) else {
            return XCTFail("A user start must not be bounded by the recovery budget")
        }
        XCTAssertEqual(newState, .starting)
    }

    /// The error text stays on screen while the retry is in flight and is cleared
    /// only once the tunnel actually comes up.
    func testLastErrorStaysVisibleUntilAStartSucceeds() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.errorOccurred("Device not found"))
        XCTAssertEqual(stateMachine.lastError, "Device not found")

        stateMachine.send(.startRequested(mode: .usb))
        XCTAssertEqual(stateMachine.lastError, "Device not found",
                       "the error must stay visible while the restart is in flight")

        stateMachine.send(.processLaunched(pid: 4242))
        XCTAssertEqual(stateMachine.lastError, "Device not found",
                       "still visible until the connection is established")

        let info = TunnelInfo(
            rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .usb,
            interface: nil, processId: 4242
        )
        stateMachine.send(.connectionEstablished(info: info))

        XCTAssertEqual(stateMachine.currentState, .running)
        XCTAssertNil(stateMachine.lastError, "a successful start clears the error")
    }

    // MARK: - Context Tests

    func testContextTracksActiveMode() {
        stateMachine.send(.startRequested(mode: .usb))
        XCTAssertEqual(stateMachine.currentContext.activeMode, .usb)
    }

    func testContextClearsOnReset() {
        // Set up some state
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.processLaunched(pid: 12345))

        stateMachine.reset()

        XCTAssertEqual(stateMachine.currentState, .idle)
        XCTAssertNil(stateMachine.currentContext.activeMode)
        XCTAssertTrue(stateMachine.currentContext.activeProcessIds.isEmpty)
    }

    func testContextUpdatesStatusMessage() {
        stateMachine.send(.startRequested(mode: .wifi))
        XCTAssertNotNil(stateMachine.statusMessage)
        XCTAssertTrue(stateMachine.statusMessage?.contains("WiFi") ?? false)
    }

    // MARK: - Event Equality Tests

    func testEventEquality() {
        XCTAssertEqual(
            TunnelEvent.startRequested(mode: .usb),
            TunnelEvent.startRequested(mode: .usb)
        )
        XCTAssertNotEqual(
            TunnelEvent.startRequested(mode: .usb),
            TunnelEvent.startRequested(mode: .wifi)
        )
        XCTAssertEqual(TunnelEvent.stopRequested, TunnelEvent.stopRequested)
        XCTAssertEqual(
            TunnelEvent.errorOccurred("test"),
            TunnelEvent.errorOccurred("test")
        )
    }

    // MARK: - Action Tests

    func testActionsAreEmitted() async throws {
        stateMachine.send(.startRequested(mode: .usb))

        // Wait for async action handler
        try await Task.sleep(nanoseconds: 100_000_000)

        // Should have emitted launchProcess action
        XCTAssertTrue(recordedActions.contains(where: {
            if case .launchProcess(let mode) = $0 { return mode == .usb }
            return false
        }))
    }

    // MARK: - Complete Lifecycle Tests

    func testCompleteSuccessfulLifecycle() {
        // Start tunnel
        let startResult = stateMachine.send(.startRequested(mode: .usb))
        XCTAssertEqual(stateMachine.currentState, .starting)

        // Process launches
        stateMachine.send(.processLaunched(pid: 54321))
        XCTAssertTrue(stateMachine.currentContext.activeProcessIds.contains(54321))

        // Connection established
        let info = TunnelInfo(
            rsdAddress: "192.0.2.1",
            rsdPort: 62078,
            mode: .usb,
            interface: "en0",
            processId: 54321
        )
        stateMachine.send(.connectionEstablished(info: info))
        XCTAssertEqual(stateMachine.currentState, .running)
        XCTAssertTrue(stateMachine.isActive)

        // Stop requested
        stateMachine.send(.stopRequested)
        XCTAssertEqual(stateMachine.currentState, .stopping)

        // Process stops
        stateMachine.send(.processStopped)
        XCTAssertEqual(stateMachine.currentState, .idle)
        XCTAssertFalse(stateMachine.isActive)
    }

    func testCompleteFailureRecoveryLifecycle() {
        // Start tunnel
        stateMachine.send(.startRequested(mode: .wifi))
        XCTAssertEqual(stateMachine.currentState, .starting)

        // First failure
        stateMachine.send(.errorOccurred("No device"))
        if case .error = stateMachine.currentState {
            XCTAssertEqual(stateMachine.currentContext.retryCount, 0)
        } else {
            XCTFail("Expected error state")
        }

        // First recovery
        stateMachine.send(.recoveryAttempted)
        XCTAssertEqual(stateMachine.currentState, .starting)
        XCTAssertEqual(stateMachine.currentContext.retryCount, 1)

        // Success on retry
        let info = TunnelInfo(rsdAddress: "127.0.0.1", rsdPort: 50000, mode: .wifi, interface: nil, processId: nil)
        stateMachine.send(.connectionEstablished(info: info))
        XCTAssertEqual(stateMachine.currentState, .running)

        // Retry count should reset on success
        XCTAssertEqual(stateMachine.currentContext.retryCount, 0)
    }

    // MARK: - Thread Safety Tests (MainActor)

    func testMainActorIsolation() {
        // This test verifies that the state machine properly isolates on MainActor
        // The fact that this compiles and runs without data races is the test

        Task { @MainActor in
            let machine = TunnelStateMachine()
            machine.send(.startRequested(mode: .usb))
            XCTAssertEqual(machine.currentState, .starting)
        }
    }

    // MARK: - Debugging Support Tests

    #if DEBUG
    func testEventHistoryIsRecorded() {
        stateMachine.send(.startRequested(mode: .usb))
        stateMachine.send(.processLaunched(pid: 123))
        stateMachine.send(.stopRequested)

        let history = stateMachine.testEventHistory
        XCTAssertEqual(history.count, 3)
        XCTAssertEqual(history[0], .startRequested(mode: .usb))
        XCTAssertEqual(history[1], .processLaunched(pid: 123))
        XCTAssertEqual(history[2], .stopRequested)
    }

    func testTransitionHistoryIsRecorded() {
        stateMachine.send(.startRequested(mode: .usb))

        let history = stateMachine.testTransitionHistory
        XCTAssertFalse(history.isEmpty)
        XCTAssertEqual(history[0].from, .idle)
        XCTAssertEqual(history[0].to, .starting)
    }
    #endif
}

/// BL-017 / AUDIT-14 (non-updater): offloads `/bin/ps` off `@MainActor` via
/// `BoundedProcessRunner`, cancels queued `actionChain` on `TunnelStateMachine.reset()`,
/// eliminates the 1-tick `.receive(on: RunLoop.main)` lag in `TunneldManager`, and
/// surfaces an error alert instead of silently refusing quit when `.quitWithoutClearing` fails.
@MainActor
final class Audit14TunnelRuntimeTests: XCTestCase {
    func testStateMachineResetCancelsQueuedActionChainAndClearsContextBeforePublishingIdle() async throws {
        let machine = TunnelStateMachine()
        #if DEBUG
        machine.testModeEnabled = true
        #endif

        var startedFirstAction = false
        var firstActionContinuation: CheckedContinuation<Void, Never>?
        var executedActions: [TunnelAction] = []
        machine.actionHandler = { action in
            executedActions.append(action)
            if !startedFirstAction {
                startedFirstAction = true
                await withCheckedContinuation { firstActionContinuation = $0 }
            }
        }

        // Trigger a first action that suspends, then queue a second transition behind it.
        machine.send(.startRequested(mode: .wifi))
        let deadline = Date().addingTimeInterval(2)
        while !startedFirstAction && Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(startedFirstAction)
        machine.send(.errorOccurred("boom"))
        XCTAssertEqual(machine.lastError, "boom")

        var observedErrorOnIdlePublish: String? = "sentinel"
        let cancellable = machine.$state.dropFirst().sink { newState in
            if newState == .idle {
                observedErrorOnIdlePublish = machine.lastError
            }
        }
        defer { cancellable.cancel() }

        // Reset must cancel the queued actionChain and clear context BEFORE publishing `.idle`.
        machine.reset()
        XCTAssertNil(observedErrorOnIdlePublish, "reset() must clear context before publishing .idle")

        // Resume the first action and enqueue a fresh post-reset transition whose action
        // signals deterministically once the queue drains (no fixed-duration sleep).
        var postResetActionRan = false
        let previousHandler = machine.actionHandler
        machine.actionHandler = { action in
            if case .logTransition(_, .starting, _) = action {
                postResetActionRan = true
            }
            await previousHandler?(action)
        }
        firstActionContinuation?.resume()
        machine.send(.startRequested(mode: .usb))
        let drainDeadline = Date().addingTimeInterval(2)
        while !postResetActionRan && Date() < drainDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(postResetActionRan, "post-reset action should execute once the machine resets")
        XCTAssertFalse(
            executedActions.contains(where: {
                if case .cleanupResources = $0 { return true }
                return false
            }),
            "reset() must cancel queued pre-reset .errorOccurred actions"
        )
    }

    func testTunnelProcessTerminatorCommandLineIsAsyncAndUsesBoundedProcessRunner() async throws {
        let command = await TunnelProcessTerminator.commandLine(of: getpid())
        XCTAssertNotNil(command, "commandLine(of:) should return current process command line")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/TunneldManager.swift"),
            encoding: .utf8
        )
        guard let fnStart = source.range(of: "static func commandLine(of pid: Int32)"),
              let fnEnd = source.range(of: "private static func waitForExit", range: fnStart.lowerBound..<source.endIndex) else {
            return XCTFail("Could not locate commandLine(of:) in TunneldManager.swift")
        }
        let body = String(source[fnStart.lowerBound..<fnEnd.lowerBound])
        XCTAssertTrue(body.contains("async -> String?"), "commandLine(of:) must be async to avoid blocking @MainActor")
        XCTAssertTrue(body.contains("BoundedProcessRunner"), "commandLine(of:) must run /bin/ps through BoundedProcessRunner")
        XCTAssertFalse(body.contains("waitUntilExit()"), "commandLine(of:) must not block synchronously on waitUntilExit()")
    }

    func testTunneldManagerStateSyncHasNoRunLoopLag() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repoRoot.appendingPathComponent("PathChanger/Device/TunneldManager.swift"),
            encoding: .utf8
        )
        guard let sinkStart = source.range(of: "stateMachineCancellable = stateMachine.$state"),
              let sinkEnd = source.range(of: ".sink {", range: sinkStart.lowerBound..<source.endIndex) else {
            return XCTFail("Could not locate stateMachine.$state subscription in TunneldManager.swift")
        }
        let chain = String(source[sinkStart.lowerBound..<sinkEnd.upperBound])
        XCTAssertFalse(
            chain.contains(".receive(on: RunLoop.main)"),
            "TunneldManager and TunnelStateMachine are both @MainActor; drop 1-tick RunLoop.main lag"
        )
        guard let syncStart = source.range(of: "private func syncStateWithStateMachine(_ newState: TunnelState)"),
              let syncEnd = source.range(of: "static let shared = TunneldManager()", range: syncStart.lowerBound..<source.endIndex) else {
            return XCTFail("Could not locate syncStateWithStateMachine in TunneldManager.swift")
        }
        let syncBody = String(source[syncStart.lowerBound..<syncEnd.lowerBound])
        guard let stateAssign = syncBody.range(of: "state = newState"),
              let tunnelInfoAssign = syncBody.range(of: "tunnelInfo = stateMachine.currentContext.tunnelInfo") else {
            return XCTFail("Expected state and tunnelInfo assignments in syncStateWithStateMachine")
        }
        XCTAssertLessThan(
            tunnelInfoAssign.lowerBound,
            stateAssign.lowerBound,
            "syncStateWithStateMachine must copy metadata before publishing state = newState"
        )

        let machine = TunnelStateMachine()
        machine.send(.startRequested(mode: .wifi))
        if case .success(_, let actions) = machine.send(.errorOccurred("start failed")) {
            XCTAssertTrue(
                actions.contains(.stopHealthMonitor),
                "Failed start must stop any prior health monitor left after reset()"
            )
        } else {
            XCTFail("Expected .starting -> .errorOccurred transition to succeed")
        }
    }

    func testQuitWithoutClearingFailureSurfacesAlertInsteadOfSilentRefusal() {
        var alertMessages: [String] = []
        var replies: [Bool] = []

        AppDelegate.completeQuitWithoutClearing(
            result: .failed("Helper process refused to stop"),
            presentFailureAlert: { alertMessages.append($0) },
            reply: { replies.append($0) }
        )
        XCTAssertEqual(alertMessages, ["Helper process refused to stop"],
                       "Failed quit-without-clearing must surface an error alert instead of silently refusing quit")
        XCTAssertEqual(replies, [false])

        alertMessages.removeAll()
        replies.removeAll()
        AppDelegate.completeQuitWithoutClearing(
            result: .terminate,
            presentFailureAlert: { alertMessages.append($0) },
            reply: { replies.append($0) }
        )
        XCTAssertTrue(alertMessages.isEmpty)
        XCTAssertEqual(replies, [true])
    }
}
