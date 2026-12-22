//
//  TunnelHealthMonitor.swift
//  PathChanger
//
//  Monitors tunnel connection health and manages persistent connections
//  Target: <50ms latency, automatic failover, connection pooling
//

import Foundation
import Combine
import Network

// MARK: - Tunnel Health Status

enum TunnelHealthStatus: Equatable {
    case healthy
    case degraded(reason: String)
    case critical(reason: String)
    case disconnected

    var isHealthy: Bool {
        if case .healthy = self {
            return true
        }
        return false
    }
}

// MARK: - Connection Metrics

struct ConnectionMetrics {
    var averageLatencyMs: Double = 0
    var maxLatencyMs: Double = 0
    var minLatencyMs: Double = Double.infinity
    var successfulPings: Int = 0
    var failedPings: Int = 0
    var consecutiveFailures: Int = 0
    var lastPingTime: Date?
    var uptime: TimeInterval = 0

    var successRate: Double {
        let total = successfulPings + failedPings
        guard total > 0 else { return 0 }
        return Double(successfulPings) / Double(total) * 100
    }

    mutating func recordPing(latencyMs: Double, success: Bool) {
        if success {
            successfulPings += 1
            consecutiveFailures = 0

            // Update latency stats
            if latencyMs > maxLatencyMs {
                maxLatencyMs = latencyMs
            }
            if latencyMs < minLatencyMs {
                minLatencyMs = latencyMs
            }

            // Rolling average
            let alpha = 0.2 // Weight for new value
            if averageLatencyMs == 0 {
                averageLatencyMs = latencyMs
            } else {
                averageLatencyMs = averageLatencyMs * (1 - alpha) + latencyMs * alpha
            }
        } else {
            failedPings += 1
            consecutiveFailures += 1
        }

        lastPingTime = Date()
    }

    mutating func reset() {
        averageLatencyMs = 0
        maxLatencyMs = 0
        minLatencyMs = Double.infinity
        successfulPings = 0
        failedPings = 0
        consecutiveFailures = 0
        lastPingTime = nil
        uptime = 0
    }
}

// MARK: - Tunnel Endpoint Probing

/// Probes whether a tunnel's RSD endpoint is actually reachable.
///
/// A `--native` pymobiledevice3 tunnel process can stay alive after the underlying
/// Apple/remotepairingd tunnel dies (phone locked, Wi-Fi dropped), so a live PID does
/// not mean a usable tunnel. Health checks probe the RSD endpoint when tunnel info
/// carries one and treat an unreachable endpoint exactly like a failed liveness check.
protocol TunnelEndpointProbing {
    func isReachable(host: String, port: Int, timeoutSeconds: Double) async -> Bool
}

/// Narrow connection seam confined to `NWConnectionEndpointProber.probeQueue` so unit tests
/// can deterministically test cancellation of a pending probe without depending on external routing.
protocol EndpointProbeConnection: AnyObject {
    var onStateUpdate: ((NWConnection.State) -> Void)? { get set }
    func start(on queue: DispatchQueue)
    func cancel()
}

private final class LiveEndpointProbeConnection: EndpointProbeConnection {
    private let connection: NWConnection

    init(host: String, port: NWEndpoint.Port) {
        self.connection = NWConnection(
            to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port),
            using: .tcp
        )
    }

    var onStateUpdate: ((NWConnection.State) -> Void)? {
        get { connection.stateUpdateHandler }
        set { connection.stateUpdateHandler = newValue }
    }

    func start(on queue: DispatchQueue) { connection.start(queue: queue) }
    func cancel() { connection.cancel() }
}

/// TCP reachability probe built on Network.framework.
///
/// Opens a connection to the endpoint and lets the TCP handshake be the probe — no
/// payload is sent. Resolves `true` from `.ready`; `false` from `.failed`, `.waiting`,
/// or the timeout, whichever comes first. All completion paths run on one serial queue
/// so the continuation is resumed exactly once.
struct NWConnectionEndpointProber: TunnelEndpointProbing {
    private static let probeQueue = DispatchQueue(label: "com.pathchanger.tunnelhealth.endpointprobe")
    private let makeConnection: @Sendable (String, NWEndpoint.Port) -> any EndpointProbeConnection

    init(
        makeConnection: @escaping @Sendable (String, NWEndpoint.Port) -> any EndpointProbeConnection = { host, port in
            LiveEndpointProbeConnection(host: host, port: port)
        }
    ) {
        self.makeConnection = makeConnection
    }

    private final class ProbeGate: @unchecked Sendable {
        private let connection: any EndpointProbeConnection
        private var continuation: CheckedContinuation<Bool, Never>?
        private var finished = false
        private var cancelledBeforeStart = false
        private var timeoutItem: DispatchWorkItem?

        init(connection: any EndpointProbeConnection) { self.connection = connection }

        func attach(_ continuation: CheckedContinuation<Bool, Never>, timeoutSeconds: Double) {
            if cancelledBeforeStart || finished {
                finished = true
                connection.cancel()
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            connection.onStateUpdate = { [weak self] state in
                switch state {
                case .ready:
                    self?.complete(true)
                case .failed, .waiting, .cancelled:
                    self?.complete(false)
                case .setup, .preparing:
                    break
                @unknown default:
                    break
                }
            }
            let item = DispatchWorkItem { [weak self] in self?.complete(false) }
            timeoutItem = item
            NWConnectionEndpointProber.probeQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
            connection.start(on: NWConnectionEndpointProber.probeQueue)
        }

        func cancel() {
            cancelledBeforeStart = true
            complete(false)
        }

        func complete(_ reachable: Bool) {
            guard !finished else { return }
            finished = true
            timeoutItem?.cancel()
            timeoutItem = nil
            connection.onStateUpdate = nil
            connection.cancel()
            continuation?.resume(returning: reachable)
            continuation = nil
        }
    }

    func isReachable(host: String, port: Int, timeoutSeconds: Double) async -> Bool {
        // UInt16(port) traps on out-of-range input (a corrupt RSD port, a negative
        // Int); the checked conversion refuses it as unreachable instead.
        guard !Task.isCancelled,
              let nwPortValue = UInt16(exactly: port),
              let nwPort = NWEndpoint.Port(rawValue: nwPortValue) else {
            return false
        }

        let connection = makeConnection(host, nwPort)
        let gate = ProbeGate(connection: connection)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.probeQueue.async {
                    gate.attach(continuation, timeoutSeconds: timeoutSeconds)
                }
            }
        } onCancel: {
            Self.probeQueue.async {
                gate.cancel()
            }
        }
    }
}

// MARK: - Tunnel Health Monitor

@MainActor
class TunnelHealthMonitor: ObservableObject {
    @Published private(set) var healthStatus: TunnelHealthStatus = .disconnected
    @Published private(set) var metrics: ConnectionMetrics = ConnectionMetrics()

    private var healthCheckTask: Task<Void, Never>?
    private var connectionStartTime: Date?
    private let healthCheckInterval: TimeInterval = 2.0 // Check every 2 seconds (reduced from 5s for faster detection)
    private let latencyThreshold: Double = 50.0 // Target <50ms
    private let degradedLatencyThreshold: Double = 100.0 // >100ms is degraded
    private let endpointProbeTimeout: TimeInterval = 1.0 // Probe deadline; must resolve inside the 2s check interval
    let maxConsecutiveFailures: Int = 3 // Internal for tests: failed checks before the failure handler fires

    /// Endpoint probes open real sockets. A success means the endpoint completed a full
    /// TCP handshake; re-probing it on every 2 s check is needless descriptor churn
    /// across long sessions. Successes are cadence-bounded; failures keep probing every
    /// check so a dead endpoint still crosses the failure threshold at full speed.
    private var lastSuccessfulEndpointProbeAt: ContinuousClock.Instant? // AUDIT-12: monotonic
    private let endpointProbeSuccessInterval: TimeInterval = 5.0

    /// Endpoint prober used by the health check when tunnel info carries a usable RSD
    /// endpoint. Injectable for tests; the default opens a real TCP connection.
    var endpointProber: TunnelEndpointProbing = NWConnectionEndpointProber()

    /// Liveness of the helper-owned device connection: the helper lists `/` over DVT
    /// with a bounded timeout. Its RSD is in-process, so there is no socket to probe
    /// from here. Set by TunneldManager; nil reports the connection unhealthy.
    var helperConnectionProbe: ((TunnelInfo) async -> Bool)?

    // MARK: Failure notification
    private var onFailureDetected: (() -> Void)?

    /// Non-blocking liveness check. `kill(pid, 0)` replaces a `/bin/ps` spawn that ran
    /// with `waitUntilExit()` on the main actor every 2 s. EPERM means the process
    /// exists but belongs to another user (a root-owned leftover tunnel).
    nonisolated static func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    // MARK: Monitoring Control

    func startMonitoring() {
        stopMonitoring()
        connectionStartTime = Date()

        // [weak self] or the task retains the monitor forever: every discarded owner
        // (e.g. an AppState in a test, or a replaced DeviceStateManager) would leave an
        // immortal monitor ticking /bin/ps and endpoint probes every 2 s — the root
        // cause of the suite's file-descriptor exhaustion and ghost health reports.
        healthCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.performHealthCheck()
                try? await Task.sleep(nanoseconds: UInt64(self.healthCheckInterval * 1_000_000_000))
            }
        }
    }

    func stopMonitoring() {
        healthCheckTask?.cancel()
        healthCheckTask = nil
        connectionStartTime = nil
        healthStatus = .disconnected
    }

    // MARK: Failure Notification

    func setFailureNotificationHandler(_ handler: @escaping () -> Void) {
        onFailureDetected = handler
    }

    // MARK: Health Check

    /// Runs one health-check cycle. Internal for tests.
    func performHealthCheck() async {
        guard TunneldManager.shared.isRunning else {
            healthStatus = .disconnected
            metrics.reset()
            return
        }

        // Update uptime
        if let startTime = connectionStartTime {
            metrics.uptime = Date().timeIntervalSince(startTime)
        }

        // Perform ping by checking tunnel info availability
        let startTime = Date()
        let pingSuccessful = await checkTunnelConnectivity()
        guard !Task.isCancelled else { return }
        let latencyMs = Date().timeIntervalSince(startTime) * 1000

        // Record metrics
        metrics.recordPing(latencyMs: latencyMs, success: pingSuccessful)

        // Evaluate health status
        evaluateHealthStatus(latencyMs: latencyMs, pingSuccess: pingSuccessful)
    }

    private func checkTunnelConnectivity() async -> Bool {
        // Check if tunnel info is available and valid
        guard let tunnelInfo = TunneldManager.shared.tunnelInfo else {
            return false
        }

        if tunnelInfo.channel == .helperUserspace {
            if let pid = tunnelInfo.processId, !Self.isProcessAlive(pid: pid) {
                return false
            }
            guard let probe = helperConnectionProbe else { return false }
            let alive = await probe(tunnelInfo)
            if !alive {
                Logger.debug("Helper device connection failed its liveness probe", category: .device)
            }
            return alive
        }

        // Verify process is still running if we have a PID
        if let pid = tunnelInfo.processId {
            guard Self.isProcessAlive(pid: pid) else {
                return false
            }
        } else {
            // If no PID, just verify tunnel is marked as running
            guard TunneldManager.shared.isRunning else {
                return false
            }
        }

        // A live process is not a usable tunnel: with --native, the pymobiledevice3
        // process stays alive after the underlying Apple/remotepairingd tunnel dies
        // (phone locked, Wi-Fi dropped), so the RSD endpoint must be probed. An
        // unreachable endpoint counts exactly like a failed liveness check. Without a
        // usable RSD endpoint there is nothing to probe — keep the process verdict.
        guard tunnelInfo.isUsable else {
            return true
        }

        if let lastSuccess = lastSuccessfulEndpointProbeAt,
           lastSuccess.duration(to: .now) < .seconds(endpointProbeSuccessInterval) {
            return true
        }

        let reachable = await endpointProber.isReachable(
            host: tunnelInfo.rsdAddress,
            port: tunnelInfo.rsdPort,
            timeoutSeconds: endpointProbeTimeout
        )
        recordEndpointProbeOutcome(reachable: reachable, tunnelInfo: tunnelInfo)
        return reachable
    }

    private func recordEndpointProbeOutcome(reachable: Bool, tunnelInfo: TunnelInfo) {
        guard !Task.isCancelled else { return }
        if reachable {
            lastSuccessfulEndpointProbeAt = ContinuousClock.now
        } else {
            lastSuccessfulEndpointProbeAt = nil
            Logger.debug(
                "Tunnel endpoint \(tunnelInfo.rsdAddress):\(tunnelInfo.rsdPort) unreachable — reporting unhealthy despite a live process",
                category: .device
            )
        }
    }

    private func evaluateHealthStatus(latencyMs: Double, pingSuccess: Bool) {
        if !pingSuccess {
            if metrics.consecutiveFailures >= maxConsecutiveFailures {
                healthStatus = .critical(reason: "\(metrics.consecutiveFailures) consecutive ping failures")
                // Immediately notify of critical failure
                onFailureDetected?()
                Logger.error("🔴 CRITICAL: Tunnel connectivity lost after \(metrics.consecutiveFailures) failed pings", category: .device)
            } else {
                healthStatus = .degraded(reason: "Ping failed (attempt \(metrics.consecutiveFailures)/\(maxConsecutiveFailures))")
                Logger.error("🟡 Tunnel connectivity degraded: \(metrics.consecutiveFailures)/\(maxConsecutiveFailures) failures", category: .device)
            }
            return
        }

        // Evaluate latency
        if latencyMs > degradedLatencyThreshold {
            healthStatus = .degraded(reason: String(format: "High latency: %.1fms", latencyMs))
        } else if latencyMs > latencyThreshold {
            healthStatus = .degraded(reason: String(format: "Elevated latency: %.1fms", latencyMs))
        } else {
            healthStatus = .healthy
        }
    }

    // MARK: Statistics

    func resetMetrics() {
        metrics.reset()
    }
}
