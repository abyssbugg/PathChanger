//
//  ReliabilityManagerTests.swift
//  PathChangerTests
//
//  Tests for ReliabilityManager (REL-001)
//

import XCTest
@testable import PathChanger

// MARK: - Reconnection Strategy Tests

final class ReconnectionStrategyTests: XCTestCase {

    func testDefaultStrategyValues() {
        let strategy = ReconnectionStrategy.default

        XCTAssertEqual(strategy.maxAttempts, 5)
        XCTAssertEqual(strategy.initialDelaySeconds, 1.0)
        XCTAssertEqual(strategy.maxDelaySeconds, 30.0)
        XCTAssertEqual(strategy.backoffMultiplier, 2.0)
        XCTAssertEqual(strategy.jitterFactor, 0.25)
    }

    func testAggressiveStrategyValues() {
        let strategy = ReconnectionStrategy.aggressive

        XCTAssertEqual(strategy.maxAttempts, 10)
        XCTAssertEqual(strategy.initialDelaySeconds, 0.5)
        XCTAssertEqual(strategy.maxDelaySeconds, 60.0)
        XCTAssertEqual(strategy.backoffMultiplier, 1.5)
        XCTAssertEqual(strategy.jitterFactor, 0.2)
    }

    func testConservativeStrategyValues() {
        let strategy = ReconnectionStrategy.conservative

        XCTAssertEqual(strategy.maxAttempts, 3)
        XCTAssertEqual(strategy.initialDelaySeconds, 2.0)
        XCTAssertEqual(strategy.maxDelaySeconds, 15.0)
        XCTAssertEqual(strategy.backoffMultiplier, 2.0)
        XCTAssertEqual(strategy.jitterFactor, 0.3)
    }

    func testExponentialBackoff() {
        let strategy = ReconnectionStrategy(
            maxAttempts: 5,
            initialDelaySeconds: 1.0,
            maxDelaySeconds: 100.0,
            backoffMultiplier: 2.0,
            jitterFactor: 0 // No jitter for deterministic test
        )

        // Base delays without jitter: 1, 2, 4, 8, 16
        XCTAssertEqual(strategy.delayForAttempt(1), 1.0, accuracy: 0.001)
        XCTAssertEqual(strategy.delayForAttempt(2), 2.0, accuracy: 0.001)
        XCTAssertEqual(strategy.delayForAttempt(3), 4.0, accuracy: 0.001)
        XCTAssertEqual(strategy.delayForAttempt(4), 8.0, accuracy: 0.001)
        XCTAssertEqual(strategy.delayForAttempt(5), 16.0, accuracy: 0.001)
    }

    func testMaxDelayCap() {
        let strategy = ReconnectionStrategy(
            maxAttempts: 10,
            initialDelaySeconds: 1.0,
            maxDelaySeconds: 10.0,
            backoffMultiplier: 2.0,
            jitterFactor: 0
        )

        // Attempt 5 would be 16s but capped at 10s
        XCTAssertEqual(strategy.delayForAttempt(5), 10.0, accuracy: 0.001)
        XCTAssertEqual(strategy.delayForAttempt(6), 10.0, accuracy: 0.001)
    }

    func testJitterApplied() {
        let strategy = ReconnectionStrategy(
            maxAttempts: 5,
            initialDelaySeconds: 10.0,
            maxDelaySeconds: 100.0,
            backoffMultiplier: 1.0, // Keep base delay constant
            jitterFactor: 0.2
        )

        // With 20% jitter on 10s delay, should be 8-12s
        var delays: [Double] = []
        for _ in 0..<100 {
            delays.append(strategy.delayForAttempt(1))
        }

        let minDelay = delays.min()!
        let maxDelay = delays.max()!

        XCTAssertGreaterThanOrEqual(minDelay, 7.9, "Min delay should be around 8s")
        XCTAssertLessThanOrEqual(maxDelay, 12.1, "Max delay should be around 12s")

        // Should have some variation
        let uniqueDelays = Set(delays.map { Int($0 * 100) })
        XCTAssertGreaterThan(uniqueDelays.count, 10, "Jitter should produce varied delays")
    }

    func testMinimumDelayFloor() {
        let strategy = ReconnectionStrategy(
            maxAttempts: 5,
            initialDelaySeconds: 0.2,
            maxDelaySeconds: 1.0,
            backoffMultiplier: 0.5, // Will decrease
            jitterFactor: 0.5
        )

        // Even with reduction, delay should be at least 0.1s
        for _ in 0..<50 {
            let delay = strategy.delayForAttempt(1)
            XCTAssertGreaterThanOrEqual(delay, 0.1, "Delay should never go below 0.1s")
        }
    }
}

// MARK: - Error Classification Tests

final class ErrorClassificationTests: XCTestCase {

    func testTransientErrorClassification() {
        XCTAssertTrue(ErrorClassification.transient.shouldRetry)
        XCTAssertEqual(ErrorClassification.transient.suggestedDelay, 0.5)
    }

    func testRetryableErrorClassification() {
        XCTAssertTrue(ErrorClassification.retryable.shouldRetry)
        XCTAssertEqual(ErrorClassification.retryable.suggestedDelay, 2.0)
    }

    func testPersistentErrorClassification() {
        XCTAssertFalse(ErrorClassification.persistent.shouldRetry)
        XCTAssertEqual(ErrorClassification.persistent.suggestedDelay, 10.0)
    }

    func testFatalErrorClassification() {
        XCTAssertFalse(ErrorClassification.fatal.shouldRetry)
        XCTAssertEqual(ErrorClassification.fatal.suggestedDelay, 0)
    }

    func testDeviceErrorClassification() {
        // Timeout should be transient
        let timeoutClass = ErrorClassifier.classify(DeviceError.timeout)
        XCTAssertEqual(timeoutClass, .transient)

        // Connection failed should be retryable
        let connFailClass = ErrorClassifier.classify(DeviceError.connectionFailed("test"))
        XCTAssertEqual(connFailClass, .retryable)

        // Device not found should be persistent
        let notFoundClass = ErrorClassifier.classify(DeviceError.deviceNotFound)
        XCTAssertEqual(notFoundClass, .persistent)

        // Developer mode should be fatal
        let devModeClass = ErrorClassifier.classify(DeviceError.developerModeDisabled)
        XCTAssertEqual(devModeClass, .fatal)
    }

    func testLocationInjectionErrorClassification() {
        // Timeout should be transient
        let timeoutClass = ErrorClassifier.classify(LocationInjectionError.timeout)
        XCTAssertEqual(timeoutClass, .transient)

        // Rate limited should be retryable
        let rateLimitClass = ErrorClassifier.classify(LocationInjectionError.rateLimited)
        XCTAssertEqual(rateLimitClass, .retryable)

        // Tunneld not running should be persistent
        let tunnelClass = ErrorClassifier.classify(LocationInjectionError.tunneldNotRunning)
        XCTAssertEqual(tunnelClass, .persistent)

        // Developer mode required should be fatal
        let devModeClass = ErrorClassifier.classify(LocationInjectionError.developerModeRequired)
        XCTAssertEqual(devModeClass, .fatal)
    }
}

// MARK: - Connection Recovery State Tests

final class ConnectionRecoveryStateTests: XCTestCase {

    func testConnectedState() {
        let state = ConnectionRecoveryState.connected

        XCTAssertTrue(state.isConnected)
        XCTAssertEqual(state.displayText, "Connected")
    }

    func testDisconnectedState() {
        let state = ConnectionRecoveryState.disconnected

        XCTAssertFalse(state.isConnected)
        XCTAssertEqual(state.displayText, "Disconnected")
    }

    func testReconnectingState() {
        let state = ConnectionRecoveryState.reconnecting(attempt: 2, maxAttempts: 5)

        XCTAssertFalse(state.isConnected)
        XCTAssertEqual(state.displayText, "Reconnecting (2/5)...")
    }

    func testFailedState() {
        let state = ConnectionRecoveryState.failed(reason: "Network error")

        XCTAssertFalse(state.isConnected)
        XCTAssertEqual(state.displayText, "Failed: Network error")
    }

    func testSuspendedState() {
        let state = ConnectionRecoveryState.suspended

        XCTAssertFalse(state.isConnected)
        XCTAssertEqual(state.displayText, "Suspended")
    }

    func testStateEquality() {
        XCTAssertEqual(ConnectionRecoveryState.connected, ConnectionRecoveryState.connected)
        XCTAssertNotEqual(ConnectionRecoveryState.connected, ConnectionRecoveryState.disconnected)
        XCTAssertEqual(
            ConnectionRecoveryState.reconnecting(attempt: 1, maxAttempts: 3),
            ConnectionRecoveryState.reconnecting(attempt: 1, maxAttempts: 3)
        )
    }
}

// MARK: - ReliabilityManager Integration Tests

final class ReliabilityManagerIntegrationTests: XCTestCase {

    @MainActor
    func testInitialState() async {
        let manager = ReliabilityManager()

        XCTAssertEqual(manager.recoveryState, .disconnected)
    }

    @MainActor
    func testConnectionEstablished() async {
        let manager = ReliabilityManager()

        manager.connectionEstablished()

        XCTAssertEqual(manager.recoveryState, .connected)
        XCTAssertNotNil(manager.lastConnectionTime)
    }
}
