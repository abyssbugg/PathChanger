//
//  ReliabilityManager.swift
//  PathChanger
//
//  Reliability features: auto-reconnection, session persistence, error handling
//

import Foundation
import Combine

protocol RecoverySleeping: Sendable {
    func sleep(seconds: TimeInterval) async throws
}

struct TaskRecoverySleeper: RecoverySleeping {
    func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else {
            await Task.yield()
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

// MARK: - Reconnection Strategy

/// Strategy for automatic reconnection with exponential backoff and jitter (REL-001)
struct ReconnectionStrategy {
    var maxAttempts: Int
    var initialDelaySeconds: Double
    var maxDelaySeconds: Double
    var backoffMultiplier: Double
    /// Jitter factor (0.0 - 1.0) to randomize delay and prevent thundering herd
    var jitterFactor: Double

    static let `default` = ReconnectionStrategy(
        maxAttempts: 5,
        initialDelaySeconds: 1.0,
        maxDelaySeconds: 30.0,
        backoffMultiplier: 2.0,
        jitterFactor: 0.25
    )

    static let aggressive = ReconnectionStrategy(
        maxAttempts: 10,
        initialDelaySeconds: 0.5,
        maxDelaySeconds: 60.0,
        backoffMultiplier: 1.5,
        jitterFactor: 0.2
    )

    static let conservative = ReconnectionStrategy(
        maxAttempts: 3,
        initialDelaySeconds: 2.0,
        maxDelaySeconds: 15.0,
        backoffMultiplier: 2.0,
        jitterFactor: 0.3
    )

    /// Calculate delay with exponential backoff and jitter (REL-001)
    func delayForAttempt(_ attempt: Int) -> Double {
        let baseDelay = initialDelaySeconds * pow(backoffMultiplier, Double(attempt - 1))
        let cappedDelay = min(baseDelay, maxDelaySeconds)

        // Apply jitter: delay * (1 ± jitterFactor)
        let jitterRange = cappedDelay * jitterFactor
        let jitter = Double.random(in: -jitterRange...jitterRange)

        return max(0.1, cappedDelay + jitter)
    }
}

// MARK: - Error Classification (REL-001)

/// Enhanced error classification for better recovery decisions
enum ErrorClassification {
    case transient      // Temporary, safe to retry immediately
    case retryable      // Likely to succeed with delay
    case persistent     // Unlikely to recover without intervention
    case fatal          // Cannot recover automatically

    var shouldRetry: Bool {
        switch self {
        case .transient, .retryable: return true
        case .persistent, .fatal: return false
        }
    }

    var suggestedDelay: TimeInterval {
        switch self {
        case .transient: return 0.5
        case .retryable: return 2.0
        case .persistent: return 10.0
        case .fatal: return 0
        }
    }
}

/// Classifies errors for appropriate recovery strategies
struct ErrorClassifier {
    /// Classify an error to determine recovery strategy
    static func classify(_ error: Error) -> ErrorClassification {
        // Device errors
        if let deviceError = error as? DeviceError {
            switch deviceError {
            case .timeout:
                return .transient
            case .connectionFailed:
                return .retryable
            case .deviceNotFound, .tunneldNotRunning:
                return .persistent
            case .developerModeDisabled, .pairingRequired, .trustRequired:
                return .fatal
            case .commandFailed:
                return .retryable
            }
        }

        // Location injection errors
        if let injectionError = error as? LocationInjectionError {
            switch injectionError {
            case .timeout:
                return .transient
            case .injectionFailed, .clearFailed, .noHeldSession:
                return .retryable
            case .deviceNotFound, .tunneldNotRunning, .endpointUnreachable:
                return .persistent
            case .developerModeRequired, .unsupportedIOSVersion:
                return .fatal
            case .invalidCoordinates, .rateLimited, .outputSizeExceeded:
                return .retryable
            }
        }

        // Network errors
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost:
                return .transient
            case .notConnectedToInternet, .cannotFindHost:
                return .persistent
            default:
                return .retryable
            }
        }

        // Default classification
        return .retryable
    }
}

// MARK: - Connection Recovery State

enum ConnectionRecoveryState: Equatable {
    case connected
    case disconnected
    case reconnecting(attempt: Int, maxAttempts: Int)
    case failed(reason: String)
    case suspended

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var displayText: String {
        switch self {
        case .connected: return "Connected"
        case .disconnected: return "Disconnected"
        case .reconnecting(let attempt, let max): return "Reconnecting (\(attempt)/\(max))..."
        case .failed(let reason): return "Failed: \(reason)"
        case .suspended: return "Suspended"
        }
    }
}

// MARK: - Reliability Manager

/// Connection uptime and the recovery strategy. The old reconnect loop (L4) is gone
/// (Part C S2): automatic recovery belongs to the location session's recovery burst.
@MainActor
class ReliabilityManager: ObservableObject {
    // MARK: Published State
    @Published var recoveryState: ConnectionRecoveryState = .disconnected
    @Published var lastConnectionTime: Date?
    @Published var connectionUptime: TimeInterval = 0

    // MARK: Configuration
    var strategy: ReconnectionStrategy = .default

    // MARK: Private
    private var uptimeTimer: Timer?

    // MARK: Initialization

    init() {
        startUptimeTracking()
    }

    deinit {
        uptimeTimer?.invalidate()
    }

    // MARK: Connection Events

    func connectionEstablished() {
        recoveryState = .connected
        lastConnectionTime = Date()
    }

    // MARK: Uptime Tracking

    private func startUptimeTracking() {
        uptimeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self,
                      self.recoveryState == .connected,
                      let lastTime = self.lastConnectionTime else { return }
                self.connectionUptime = Date().timeIntervalSince(lastTime)
            }
        }
    }
}

// MARK: - Error Handler

/// Centralized error handling with user-friendly messages
class ErrorHandler: ObservableObject {
    @Published var currentError: AppError?
    @Published var errorHistory: [AppError] = []

    private let maxHistorySize = 50

    // MARK: App Error

    struct AppError: Identifiable {
        let id = UUID()
        let type: ErrorType
        let message: String
        let suggestion: String?
        let timestamp: Date
        let isRecoverable: Bool
        let action: ErrorAction?
    }

    enum ErrorType {
        case connection
        case device
        case location
        case permission
        case network
        case system
        case iosVersionUnsupported
    }

    enum ErrorAction {
        case retry
        case openSettings
        case startTunneld
        case enableDeveloperMode
        case checkConnection
    }

    // MARK: Handle Error

    func handle(_ error: Error, context: String? = nil) {
        let appError = createAppError(from: error, context: context)
        currentError = appError
        addToHistory(appError)
    }

    func handle(message: String, type: ErrorType = .system, suggestion: String? = nil, action: ErrorAction? = nil) {
        let appError = AppError(
            type: type,
            message: message,
            suggestion: suggestion,
            timestamp: Date(),
            isRecoverable: action != nil,
            action: action
        )
        currentError = appError
        addToHistory(appError)
    }

    func clearCurrentError() {
        currentError = nil
    }

    func clearHistory() {
        errorHistory.removeAll()
    }

    // MARK: Private

    private func createAppError(from error: Error, context: String?) -> AppError {
        // Device errors
        if let deviceError = error as? DeviceError {
            return AppError(
                type: .device,
                message: deviceError.localizedDescription,
                suggestion: deviceError.recoverySuggestion,
                timestamp: Date(),
                isRecoverable: true,
                action: actionForDeviceError(deviceError)
            )
        }

        // Location injection errors
        if let injectionError = error as? LocationInjectionError {
            return AppError(
                type: .location,
                message: injectionError.localizedDescription,
                suggestion: injectionError.recoverySuggestion,
                timestamp: Date(),
                isRecoverable: true,
                action: actionForInjectionError(injectionError)
            )
        }

        // GPX errors
        if let gpxError = error as? GPXParserError {
            return AppError(
                type: .system,
                message: gpxError.localizedDescription,
                suggestion: nil,
                timestamp: Date(),
                isRecoverable: false,
                action: nil
            )
        }

        // Generic error
        return AppError(
            type: .system,
            message: context != nil ? "\(context!): \(error.localizedDescription)" : error.localizedDescription,
            suggestion: nil,
            timestamp: Date(),
            isRecoverable: false,
            action: nil
        )
    }

    private func actionForDeviceError(_ error: DeviceError) -> ErrorAction? {
        switch error {
        case .tunneldNotRunning: return .startTunneld
        case .developerModeDisabled: return .enableDeveloperMode
        case .connectionFailed, .deviceNotFound: return .checkConnection
        case .pairingRequired, .trustRequired: return .checkConnection
        default: return .retry
        }
    }

    private func actionForInjectionError(_ error: LocationInjectionError) -> ErrorAction? {
        switch error {
        case .tunneldNotRunning: return .startTunneld
        case .developerModeRequired: return .enableDeveloperMode
        case .deviceNotFound: return .checkConnection
        case .unsupportedIOSVersion: return nil
        default: return .retry
        }
    }

    private func addToHistory(_ error: AppError) {
        errorHistory.insert(error, at: 0)
        if errorHistory.count > maxHistorySize {
            errorHistory.removeLast()
        }
    }
}
