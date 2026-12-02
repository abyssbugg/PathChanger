//
//  DevLocationBridge.swift
//  PathChanger
//
//  Bridge to pymobiledevice3 for location injection on capability-compatible iOS
//  Supports both USB (--udid) and WiFi via lockdown tunnel (--rsd)
//

import Darwin
import Foundation
import Combine

// MARK: - Location Injection Error

/// Error types for location injection
enum LocationInjectionError: Error, LocalizedError {
    case invalidCoordinates
    case tunneldNotRunning
    case deviceNotFound
    case endpointUnreachable
    case injectionFailed(String)
    case clearFailed(String)
    case rateLimited
    case timeout
    case developerModeRequired
    case outputSizeExceeded
    case unsupportedIOSVersion(String)
    /// A Clear refused before reaching the helper: this Mac's session bookkeeping holds
    /// no session matching the one being cleared (none after a relaunch, a newer or lost
    /// one after a connection loss). Nothing was sent. Not a helper-side Clear failure.
    case noHeldSession(String)
    /// P0-4: the provider acknowledged this application but its durable confirmation
    /// failed. The receipt (nil when the acknowledgement could not be adopted) is kept:
    /// the location is uncertain, never an apply that did not happen.
    case appliedButUnconfirmed(LocationInjectionReceipt?, String)
    /// P0-4: the provider acknowledged the Clear but its durable confirmation failed.
    case clearedButUnconfirmed(String)

    /// True for the errors that mean the channel to the device is gone (not a
    /// one-off injection failure) — the class the coordinator maps to
    /// connection-lost / application-uncertain.
    var isConnectionLoss: Bool {
        switch self {
        case .tunneldNotRunning, .deviceNotFound, .endpointUnreachable:
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidCoordinates:
            return "Invalid GPS coordinates. Latitude must be -90 to 90, longitude -180 to 180."
        case .tunneldNotRunning:
            return "The selected provider requires an RSD-capable tunnel, but no usable tunnel is running."
        case .deviceNotFound:
            return "Target device not found or disconnected."
        case .endpointUnreachable:
            return "The device connection endpoint is unreachable — the device is likely locked, asleep, or off the network."
        case .injectionFailed(let reason):
            return "Location injection failed: \(reason)"
        case .clearFailed(let reason):
            return "Failed to clear simulated location: \(reason)"
        case .rateLimited:
            return "Location updates are being sent too quickly. Slow down the update rate."
        case .timeout:
            return "Location injection timed out. Check device connection."
        case .developerModeRequired:
            return "Developer Mode must be enabled on the device for location simulation."
        case .outputSizeExceeded:
            return "Subprocess output exceeded safety limit. This may indicate a malicious response."
        case .unsupportedIOSVersion(let version):
            return "Location injection failed on iOS \(version). Keep USB or Wi-Fi tunnel running and retry."
        case .noHeldSession(let reason):
            return "This Mac holds no location session for the phone (\(reason)); nothing was sent."
        case .appliedButUnconfirmed(_, let reason):
            return "The iPhone acknowledged the location, but PathChanger could not confirm it afterwards (\(reason)). The location is uncertain."
        case .clearedButUnconfirmed(let reason):
            return "The iPhone acknowledged the Clear, but PathChanger could not confirm it afterwards (\(reason))."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .tunneldNotRunning:
            return "Open PathChanger Settings and choose Start Tunnel."
        case .developerModeRequired:
            return "Settings > Privacy & Security > Developer Mode > Enable"
        case .deviceNotFound:
            return "1. Check USB connection or Wi-Fi\n2. Trust this computer on the device\n3. Refresh device list"
        case .endpointUnreachable:
            return "Wake and unlock the device, confirm it is on the same Wi-Fi (or reconnect USB), then retry. Spoofing state is preserved as uncertain, not cleared."
        case .outputSizeExceeded:
            return "If this persists, check pymobiledevice3 installation or report a bug."
        case .unsupportedIOSVersion:
            return "Start Tunnel from PathChanger, keep the device on USB or the same Wi-Fi, and retry. Keep the tunnel running and the app open while a spoof is active."
        default:
            return nil
        }
    }
}

// MARK: - Injection Statistics

/// Statistics for location injection performance
struct InjectionStats {
    var totalInjections: Int = 0
    var successfulInjections: Int = 0
    var failedInjections: Int = 0
    var averageLatencyMs: Double = 0
    var lastInjectionTime: Date?

    var successRate: Double {
        guard totalInjections > 0 else { return 0 }
        return Double(successfulInjections) / Double(totalInjections) * 100
    }

    mutating func recordSuccess(latencyMs: Double) {
        totalInjections += 1
        successfulInjections += 1
        lastInjectionTime = Date()

        // Update rolling average
        let alpha = 0.1
        averageLatencyMs = averageLatencyMs * (1 - alpha) + latencyMs * alpha
    }

    mutating func recordFailure() {
        totalInjections += 1
        failedInjections += 1
        lastInjectionTime = Date()
    }
}

struct LocationBridgeSession: Equatable, Sendable {
    let sessionID: UUID
    let generation: UInt64
}

struct LocationSessionGenerationTracker: Sendable {
    fileprivate struct Record: Sendable, Equatable {
        var session: LocationBridgeSession
        var transport: LocationTransport
        /// The class the provider acknowledged (what Clear validates against).
        var endpointClass: LocationEndpointClass
        /// The class Swift last asked for (`--udid` is .direct). The helper may serve a
        /// `--udid` request over its own userspace RSD tunnel and acknowledge
        /// remoteServiceDiscovery; that is the same session, not a replacement.
        var requestedEndpointClass: LocationEndpointClass?
        var lost: Bool
        /// The loss was a completed Clear: the device holds no location for this
        /// session, so a repeated Clear of the same identity is harmless (the helper's
        /// clear is idempotent) and must be allowed. A connection loss leaves it false.
        var cleared: Bool = false
        /// The loss was `abandon(receipt:)`: the app refused a restore it had adopted. The
        /// helper record may still hold that location, so a Clear of the same identity must
        /// still validate (a Clear's counter bump is what refuses the restore, before the
        /// Clear reaches the adapter; refusing it wedged Clear, review 2026-11-01 issue 8).
        /// Acknowledgements on it are still refused. A connection loss resets it.
        var abandoned: Bool = false
    }
    private var records: [String: Record] = [:]

    mutating func resolve(
        stableDeviceID: String,
        transport: LocationTransport,
        endpointClass: LocationEndpointClass,
        minimumGeneration: UInt64? = nil
    ) -> LocationBridgeSession {
        let session = resolveIgnoringMinimum(
            stableDeviceID: stableDeviceID, transport: transport, endpointClass: endpointClass
        )
        // The app's session can be ahead of this record: after a connection loss it
        // starts the next generation before reapplying. Acknowledging on the older one
        // made every reapply and Move stale (review 2026-11-01). Generation = max(both).
        guard let minimumGeneration, session.generation < minimumGeneration,
              var record = records[stableDeviceID] else {
            return session
        }
        record.session = LocationBridgeSession(sessionID: UUID(), generation: minimumGeneration)
        records[stableDeviceID] = record
        return record.session
    }

    private mutating func resolveIgnoringMinimum(
        stableDeviceID: String,
        transport: LocationTransport,
        endpointClass: LocationEndpointClass
    ) -> LocationBridgeSession {
        if var record = records[stableDeviceID] {
            // The connection kind changed only when the request matches neither what was
            // asked for nor what the provider acknowledged on this session. Rotating on
            // every apply (asked .direct, acknowledged RSD) rejected every hop after the
            // first as stale (live 2026-11-01).
            let endpointReplaced = endpointClass != record.endpointClass
                && (record.requestedEndpointClass.map { endpointClass != $0 } ?? false)
            if record.lost || record.transport != transport || endpointReplaced {
                record.session = LocationBridgeSession(sessionID: UUID(), generation: record.session.generation + 1)
                record.transport = transport
                record.endpointClass = endpointClass
                record.requestedEndpointClass = endpointClass
                record.lost = false
                record.cleared = false
                record.abandoned = false
            } else if record.requestedEndpointClass == nil {
                // First request on a restored (relaunch-adopted) session.
                record.requestedEndpointClass = endpointClass
            }
            records[stableDeviceID] = record
            return record.session
        }
        let session = LocationBridgeSession(sessionID: UUID(), generation: 1)
        records[stableDeviceID] = Record(
            session: session, transport: transport, endpointClass: endpointClass,
            requestedEndpointClass: endpointClass, lost: false
        )
        return session
    }

    /// Opaque token for `rollbackApply`: the device record as it was before and as
    /// `resolveForApply` left it. Held by value; its fields stay file-private.
    fileprivate struct ApplyRollback: Sendable, Equatable {
        let stableDeviceID: String
        let previous: Record?
        let resolved: Record
    }

    /// `resolve` plus the bookkeeping a failed apply needs to undo exactly this
    /// resolution — and only while the record is untouched.
    fileprivate mutating func resolveForApply(
        stableDeviceID: String,
        transport: LocationTransport,
        endpointClass: LocationEndpointClass,
        minimumGeneration: UInt64? = nil
    ) -> (session: LocationBridgeSession, rollback: ApplyRollback) {
        let previous = records[stableDeviceID]
        let session = resolve(
            stableDeviceID: stableDeviceID,
            transport: transport,
            endpointClass: endpointClass,
            minimumGeneration: minimumGeneration
        )
        // resolve always leaves a record for the device it was asked about.
        let resolved = records[stableDeviceID]!
        return (session, ApplyRollback(
            stableDeviceID: stableDeviceID, previous: previous, resolved: resolved
        ))
    }

    /// Undoes `resolveForApply` — but only while the record still holds exactly what
    /// the resolve left. A Clear, loss, restore, abandon or a newer apply during the
    /// apply's await owns the record now; rolling back would resurrect a session the
    /// device already left (or wipe the Clear's flags).
    fileprivate mutating func rollbackApply(_ rollback: ApplyRollback) {
        guard records[rollback.stableDeviceID] == rollback.resolved else { return }
        if let previous = rollback.previous {
            records[rollback.stableDeviceID] = previous
        } else {
            records.removeValue(forKey: rollback.stableDeviceID)
        }
    }

    enum AdoptionError: Error, Equatable {
        case missingSession
        case staleAcknowledgement
        case transportMismatch
        case endpointMismatch
    }

    @discardableResult
    mutating func restore(
        receipt: LocationInjectionReceipt,
        stableDeviceID: String
    ) throws -> LocationBridgeSession {
        guard receipt.outcome == .applied else {
            throw AdoptionError.missingSession
        }
        if let existing = records[stableDeviceID] {
            guard existing.session.generation <= receipt.sessionGeneration else {
                throw AdoptionError.staleAcknowledgement
            }
            if existing.session.generation == receipt.sessionGeneration {
                guard existing.transport == receipt.transport else {
                    throw AdoptionError.transportMismatch
                }
                guard existing.endpointClass == receipt.endpointClass else {
                    throw AdoptionError.endpointMismatch
                }
            }
        }

        let session = LocationBridgeSession(
            sessionID: receipt.session,
            generation: receipt.sessionGeneration
        )
        records[stableDeviceID] = Record(
            session: session,
            transport: receipt.transport,
            endpointClass: receipt.endpointClass,
            requestedEndpointClass: nil,
            lost: false
        )
        return session
    }

    /// Forget a session `restore(receipt:)` installed that the app then refused: an
    /// acknowledgement on it is refused and the next apply starts a newer generation. A
    /// Clear of the same identity still validates (`abandoned`). Only the untouched
    /// restored record is forgotten: a newer session (another id or generation)
    /// or one an apply already resolved (it set `requestedEndpointClass`) belongs to a live
    /// Move. Marked lost, not removed: removing restarted generations at 1, below what the
    /// helper already acknowledged.
    mutating func abandon(receipt: LocationInjectionReceipt, stableDeviceID: String) {
        guard var record = records[stableDeviceID], !record.lost,
              record.session.sessionID == receipt.session,
              record.session.generation == receipt.sessionGeneration,
              record.requestedEndpointClass == nil else {
            return
        }
        record.lost = true
        record.abandoned = true
        records[stableDeviceID] = record
    }

    mutating func beginClear(_ identity: LocationSessionIdentity) throws {
        // A record lost to a completed Clear still validates: retrying a Clear the app
        // did not see finish (live 2026-11-01) must reach the helper again instead of
        // wedging every later Move. So does one lost to an abandoned restore.
        guard let record = records[identity.stableDeviceID],
              !record.lost || record.cleared || record.abandoned else {
            throw AdoptionError.missingSession
        }
        guard record.session.generation == identity.generation else {
            throw AdoptionError.staleAcknowledgement
        }
        guard record.transport == identity.transport else {
            throw AdoptionError.transportMismatch
        }
        guard record.endpointClass == identity.endpointClass else {
            throw AdoptionError.endpointMismatch
        }
    }

    mutating func completeClear(_ identity: LocationSessionIdentity) throws {
        try beginClear(identity)
        guard var record = records[identity.stableDeviceID] else {
            throw AdoptionError.missingSession
        }
        record.lost = true
        record.cleared = true
        records[identity.stableDeviceID] = record
    }

    mutating func adopt(
        _ acknowledgement: LocationProviderAcknowledgement,
        stableDeviceID: String,
        sessionID: UUID
    ) throws -> LocationBridgeSession {
        guard var record = records[stableDeviceID], !record.lost else {
            throw AdoptionError.missingSession
        }
        guard record.session.sessionID == sessionID,
              record.session.generation == acknowledgement.sessionGeneration else {
            throw AdoptionError.staleAcknowledgement
        }
        guard record.transport == acknowledgement.physicalTransport else {
            throw AdoptionError.transportMismatch
        }

        record.endpointClass = acknowledgement.endpointClass
        records[stableDeviceID] = record
        return record.session
    }

    mutating func markLost(stableDeviceID: String) {
        records[stableDeviceID]?.lost = true
        // A connection loss is a real loss: Clear refuses it, abandoned or not.
        records[stableDeviceID]?.abandoned = false
    }
}

enum LocationApplicationAcknowledgementRouter {
    enum RoutingError: Error, Equatable {
        case requestMismatch
    }

    static func accept(
        request: LocationApplicationRequest,
        provisionalSession: LocationBridgeSession,
        acknowledgement: LocationProviderAcknowledgement,
        generationTracker: inout LocationSessionGenerationTracker,
        completedAt: Date = Date()
    ) throws -> LocationInjectionReceipt {
        guard acknowledgement.requestID == request.id else {
            throw RoutingError.requestMismatch
        }
        let adoptedSession = try generationTracker.adopt(
            acknowledgement,
            stableDeviceID: request.target.stableDeviceID,
            sessionID: provisionalSession.sessionID
        )
        return LocationInjectionReceipt(
            session: adoptedSession.sessionID,
            acknowledgedCoordinate: request.coordinate,
            acknowledgement: acknowledgement,
            completedAt: completedAt,
            outcome: .applied
        )
    }
}

extension LocationApplicationAcknowledgementRouter {
    /// P0-4: the provider acknowledged, the durable confirmation failed. Returns the
    /// error the apply throws.
    static func acceptUnconfirmed(
        request: LocationApplicationRequest,
        provisionalSession: LocationBridgeSession,
        acknowledgement: LocationProviderAcknowledgement,
        reason: String,
        generationTracker: inout LocationSessionGenerationTracker,
        completedAt: Date = Date()
    ) -> LocationInjectionError {
        // The acknowledgement commits the session rotation it proves: no rollback. One
        // that does not match this request or its record carries no receipt, and the
        // record is left as the tracker has it.
        guard acknowledgement.requestID == request.id,
              let adopted = try? generationTracker.adopt(
                  acknowledgement,
                  stableDeviceID: request.target.stableDeviceID,
                  sessionID: provisionalSession.sessionID
              ) else {
            return .appliedButUnconfirmed(nil, reason)
        }
        return .appliedButUnconfirmed(LocationInjectionReceipt(
            session: adopted.sessionID,
            acknowledgedCoordinate: request.coordinate,
            acknowledgement: acknowledgement,
            completedAt: completedAt,
            outcome: .applied
        ), reason)
    }

    /// P0-4q: the events a queued (rate-limited) point reports when the provider
    /// acknowledged it but its durable confirmation failed.
    static func queuedUnconfirmedEvents(
        request: LocationApplicationRequest,
        provisionalSession: LocationBridgeSession,
        acknowledgement: LocationProviderAcknowledgement,
        reason: String,
        generationTracker: inout LocationSessionGenerationTracker,
        completedAt: Date = Date()
    ) -> [LocationBridgeEvent] {
        let unconfirmed = acceptUnconfirmed(
            request: request,
            provisionalSession: provisionalSession,
            acknowledgement: acknowledgement,
            reason: reason,
            generationTracker: &generationTracker,
            completedAt: completedAt
        )
        if case .appliedButUnconfirmed(let receipt?, _) = unconfirmed {
            return [.receipt(receipt), .sessionLost(nil, reason: reason)]
        }
        // An acknowledgement that does not match this point or its session: the provider
        // applied something nothing confirmed, so what the phone holds is unknown. That
        // is a loss (uncertain, the request no longer pending), not a failed command.
        Logger.error(
            "[Apply] A queued point's unconfirmed acknowledgement does not match it; reporting a loss",
            category: .device
        )
        return [.sessionLost(nil, reason: reason)]
    }
}

/// P0-4: a Clear the provider acknowledged whose durable confirmation failed.
enum LocationClearAcknowledgementRouter {
    static func commitUnconfirmed(
        session: LocationSessionIdentity,
        reason: String,
        generationTracker: inout LocationSessionGenerationTracker
    ) -> LocationInjectionError {
        // The provider ended the session: the record is invalidated as for a confirmed
        // Clear (a retry still reaches the helper; the next apply opens a new session).
        try? generationTracker.completeClear(session)
        return .clearedButUnconfirmed(reason)
    }
}

extension LocationInjectionReceipt {
    static func accepted(
        request: LocationApplicationRequest,
        endpointClass: LocationEndpointClass,
        session: LocationBridgeSession,
        outcome: LocationInjectionOutcome,
        completedAt: Date = Date()
    ) -> LocationInjectionReceipt {
        LocationInjectionReceipt(
            requestID: request.id,
            session: session.sessionID,
            coordinate: request.coordinate,
            transport: request.target.transport,
            endpointClass: endpointClass,
            sessionGeneration: session.generation,
            completedAt: completedAt,
            outcome: outcome
        )
    }
}

/// How a Clear acknowledgement relates to the session being cleared.
enum ClearAcknowledgementCheck: Equatable, Sendable {
    case matches
    /// Same transport and generation over the helper's other lane.
    case endpointDiffers
    case mismatch

    var acceptsClear: Bool { self != .mismatch }
}

// MARK: - Dev Location Bridge

/// Bridge to pymobiledevice3 for capability-compatible iOS location simulation.
///
/// `DevLocationBridge` is the core component for injecting simulated GPS coordinates
/// onto iOS devices. It uses Apple's DVT (Developer Tools) simulate-location service
/// via the pymobiledevice3 Python library.
///
/// ## Overview
///
/// This actor provides thread-safe location injection with built-in rate limiting,
/// request queuing, and comprehensive error handling. It supports both USB and WiFi
/// connections.
///
/// ## Usage Example
///
/// ```swift
/// let bridge = DevLocationBridge()
/// // `request` is a `LocationApplicationRequest` (target, coordinate, session).
/// do {
///     let receipt = try await bridge.apply(request)
///     // `.applied` only after the managed helper acknowledged it; `.queued` when rate-limited.
/// } catch {
///     print("Failed: \(error)")
/// }
/// ```
///
/// ## Connection Modes
///
/// - **Direct**: `--udid` whenever usbmux lists the device over USB or Network
/// - **RSD**: `--rsd` with an external endpoint recorded by TunneldManager
///
/// ## Delivery
///
/// Every location goes through the managed location helper (`PersistentLocationBridge`)
/// and is reported only after the helper acknowledges it; there is no per-update
/// subprocess mode.
///
/// ## Security Features
///
/// - Input sanitization for all coordinates and device IDs
/// - Rate limiting to protect device stability
///
/// - Note: Developer Mode must be enabled on the iOS device.
/// - Important: Requires pymobiledevice3 to be installed.
actor DevLocationBridge: LocationInjecting {

    init() {}

    // MARK: Rate Limiting
    /// Admits the fastest update rate Settings offers (10 Hz) indefinitely, with room for
    /// main-actor jitter between steps on the 100 ms grid (50 ms floor). The old 5/s refill and 100 ms gap stalled every 10 Hz route after
    /// about two seconds with "Location update queued" (review 2026-11-01). Movement
    /// engines already send one update at a time, so this only bounds runaway callers.
    static func makeRateLimiter() -> RateLimiter {
        RateLimiter(capacity: 10, refillRate: 12.0, minIntervalMs: 50)
    }
    private let rateLimiter = DevLocationBridge.makeRateLimiter()
    private let requestQueue = RequestQueueManager(maxQueueSize: 50)

    // MARK: Statistics
    private(set) var stats = InjectionStats()

    private var generationTracker = LocationSessionGenerationTracker()
    private var eventContinuations: [UUID: AsyncStream<LocationBridgeEvent>.Continuation] = [:]
    private var queuedApplicationContexts: [UUID: QueuedApplicationContext] = [:]
    private var queueProcessingTask: Task<Void, Never>?
    private var clearingDeviceIDs: Set<String> = []

    private struct QueuedApplicationContext: Sendable {
        let request: LocationApplicationRequest
        let endpointClass: LocationEndpointClass
        let session: LocationBridgeSession
    }

    func stopTunnelDependentSimulation() async {
        // Queued rate-limited updates (Joystick, dense routes) would reopen the
        // connection and re-apply a location the user just stopped.
        let removed = await requestQueue.removeAllRequests()
        for requestID in removed {
            queuedApplicationContexts.removeValue(forKey: requestID)
        }
        // The managed helper owns its own device connection (Option A); stopping the
        // tunnel closes that connection. The helper process itself stays up.
    }

    func events() async -> AsyncStream<LocationBridgeEvent> {
        let id = UUID()
        let pair = AsyncStream<LocationBridgeEvent>.makeStream()
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeEventContinuation(id) }
        }
        eventContinuations[id] = pair.continuation
        return pair.stream
    }

    func adoptManagedSession(
        receipt: LocationInjectionReceipt,
        stableDeviceID: String
    ) async throws {
        try generationTracker.restore(receipt: receipt, stableDeviceID: stableDeviceID)
    }

    func abandonAdoptedSession(_ receipt: LocationInjectionReceipt, stableDeviceID: String) async {
        // A Clear in progress passed `beginClear`, so it matches this record exactly and
        // the coordinator agrees with it; its completion invalidates the record. Leave the
        // record to that Clear.
        guard !clearingDeviceIDs.contains(stableDeviceID) else { return }
        generationTracker.abandon(receipt: receipt, stableDeviceID: stableDeviceID)
    }

    private func removeEventContinuation(_ id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    private func emit(_ event: LocationBridgeEvent) {
        eventContinuations.values.forEach { $0.yield(event) }
    }

    private func descriptor(for device: Device) async -> LocationConnectionDescriptor {
        let arguments = await MainActor.run {
            TunneldManager.shared.locationConnectionArguments(for: device.id)
        }
        return LocationConnectionArguments.classify(
            arguments: arguments,
            physicalTransport: device.connectionType == .wifi ? .wifi : .usb
        )
    }

    func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt {
        guard !clearingDeviceIDs.contains(request.target.stableDeviceID) else {
            Logger.error("[Apply] Refused: a Clear is in progress for this device", category: .device)
            throw LocationInjectionError.injectionFailed("Location Clear is in progress for this device")
        }

        let device = Device(
            id: request.target.stableDeviceID,
            displayName: request.target.stableDeviceID,
            connectionType: request.target.transport == .wifi ? .wifi : .usb
        )
        let connection = await descriptor(for: device)
        // `resolve` may rotate the recorded session (loss, transport or endpoint
        // change, a newer app generation) before the provider answers. That rotation
        // is committed only by a provider acknowledgement: a failed apply must leave
        // the tracker exactly as it was, or the next apply builds on a session the
        // device never entered. The rollback is scoped to this device's record and
        // only fires while nothing else touched it — a Clear or loss during the
        // apply's await owns the record.
        let (session, applyRollback) = generationTracker.resolveForApply(
            stableDeviceID: device.id,
            transport: connection.transport,
            endpointClass: connection.endpointClass,
            minimumGeneration: request.sessionGeneration
        )
        do {
            let acknowledgement = try await applyViaPersistentBridge(
                request,
                for: device,
                session: session,
                endpointClass: connection.endpointClass
            )
            let accepted = try LocationApplicationAcknowledgementRouter.accept(
                request: request,
                provisionalSession: session,
                acknowledgement: acknowledgement,
                generationTracker: &generationTracker
            )
            Logger.endRepeats(key: "DevLocationBridge.apply", category: .device)
            return accepted
        } catch LocationInjectionError.rateLimited {
            // The queued context owns this session record now; the rotation stands.
            return .accepted(
                request: request,
                endpointClass: connection.endpointClass,
                session: session,
                outcome: .queued
            )
        } catch PersistentLocationBridge.PersistentBridgeError.acknowledgedButUnconfirmed(let acknowledgement, let reason) {
            // P0-4 (audit #12, R-14): the provider applied the location; only its durable
            // confirmation failed. The acknowledgement is device truth: the session it
            // proves is adopted, never rolled back, and the location reads uncertain.
            Logger.error(
                "[Apply] Acknowledged but unconfirmed (\(request.mode), generation=\(acknowledgement.sessionGeneration)): " +
                LogRedaction.redactingDeviceIdentifiers(reason),
                category: .device
            )
            throw LocationApplicationAcknowledgementRouter.acceptUnconfirmed(
                request: request,
                provisionalSession: session,
                acknowledgement: acknowledgement,
                reason: reason,
                generationTracker: &generationTracker
            )
        } catch let cancellation as CancellationError {
            // The provider may still have applied the location before the cancel
            // landed, so the session record is kept: forgetting it would orphan a
            // held location the next Clear could not match.
            throw cancellation
        } catch {
            generationTracker.rollbackApply(applyRollback)
            Logger.error(
                "[Apply] Failed (\(request.mode), generation=\(session.generation)): " +
                LogRedaction.redactingDeviceIdentifiers(error.localizedDescription),
                category: .device,
                repeatKey: "DevLocationBridge.apply"
            )
            throw error
        }
    }

    /// Whether a Clear acknowledgement belongs to the session being cleared.
    /// Transport and generation must match. The endpoint class may differ: the helper
    /// rebuilds its device connection after an error and may come back over its other
    /// lane, and a Clear ends simulation on the whole device whichever lane carried it.
    static func checkClearAcknowledgement(
        _ acknowledgement: LocationProviderAcknowledgement,
        session: LocationSessionIdentity
    ) -> ClearAcknowledgementCheck {
        guard acknowledgement.physicalTransport == session.transport,
              acknowledgement.sessionGeneration == session.generation else {
            return .mismatch
        }
        return acknowledgement.endpointClass == session.endpointClass ? .matches : .endpointDiffers
    }

    func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws {
        guard let session else {
            Logger.error("[Clear] Refused: no acknowledged location session", category: .device)
            throw LocationInjectionError.injectionFailed("Cannot Clear without an acknowledged location session")
        }
        guard session.stableDeviceID == target.stableDeviceID else {
            Logger.error("[Clear] Refused: target does not match the acknowledged session", category: .device)
            throw LocationInjectionError.injectionFailed("Clear target does not match the acknowledged session")
        }
        guard clearingDeviceIDs.insert(target.stableDeviceID).inserted else {
            Logger.error("[Clear] Refused: a Clear is already in progress for this device", category: .device)
            throw LocationInjectionError.injectionFailed("Location Clear is already in progress for this device")
        }
        defer { clearingDeviceIDs.remove(target.stableDeviceID) }

        do {
            try generationTracker.beginClear(session)
        } catch {
            Logger.error(
                "[Clear] Session validation failed before reaching the helper: \(error) " +
                "(generation=\(session.generation) transport=\(session.transport) endpoint=\(session.endpointClass))",
                category: .device
            )
            // The managed helper is the only holder of a DVT session (Option A), and the
            // tracker records nothing that matches this one: a relaunch, or a provisional
            // session discovery published after a loss (live 2026-11-02). Typed, so the app
            // asks the helper instead of storing a Clear no retry could ever get past
            // here.
            if let refusal = error as? LocationSessionGenerationTracker.AdoptionError {
                // Clear wins over updates still queued for the device.
                let removedRequestIDs = await requestQueue.removeRequests(forDeviceID: target.stableDeviceID)
                for requestID in removedRequestIDs {
                    queuedApplicationContexts.removeValue(forKey: requestID)
                }
                throw LocationInjectionError.noHeldSession(String(describing: refusal))
            }
            throw LocationInjectionError.injectionFailed("Clear session validation failed: \(error.localizedDescription)")
        }

        let removedRequestIDs = await requestQueue.removeRequests(forDeviceID: target.stableDeviceID)
        for requestID in removedRequestIDs {
            queuedApplicationContexts.removeValue(forKey: requestID)
        }

        if let inFlightRequestID = await requestQueue.inFlightRequestID(
            forDeviceID: target.stableDeviceID
        ) {
            await requestQueue.waitForInFlightRequest(inFlightRequestID)
        }

        let device = Device(
            id: target.stableDeviceID,
            displayName: target.stableDeviceID,
            connectionType: target.transport == .wifi ? .wifi : .usb
        )
        let acknowledgement: LocationProviderAcknowledgement
        do {
            acknowledgement = try await PersistentLocationBridge.shared.clearLocation(
                for: device,
                requestID: UUID(),
                sessionGeneration: session.generation
            )
        } catch PersistentLocationBridge.PersistentBridgeError.acknowledgedButUnconfirmed(let acknowledged, let reason) {
            // P0-4 (audit #12, R-14): the provider ended the session; only the durable
            // confirmation failed. The session is ended, never restored.
            guard Self.checkClearAcknowledgement(acknowledged, session: session).acceptsClear else {
                Logger.error("[Clear] An unconfirmed Clear acknowledgement does not match the session", category: .device)
                throw LocationInjectionError.injectionFailed("Clear acknowledgement does not match the active session")
            }
            Logger.error(
                "[Clear] Acknowledged but unconfirmed: " + LogRedaction.redactingDeviceIdentifiers(reason),
                category: .device
            )
            throw LocationClearAcknowledgementRouter.commitUnconfirmed(
                session: session,
                reason: reason,
                generationTracker: &generationTracker
            )
        } catch {
            Logger.error(
                "[Clear] Helper Clear failed: " + LogRedaction.redactingDeviceIdentifiers(error.localizedDescription),
                category: .device
            )
            throw error
        }
        let acknowledgementCheck = Self.checkClearAcknowledgement(acknowledgement, session: session)
        guard acknowledgementCheck.acceptsClear else {
            Logger.error(
                "[Clear] The helper cleared the device but its acknowledgement does not match the session: " +
                "transport \(acknowledgement.physicalTransport) vs \(session.transport), " +
                "generation \(acknowledgement.sessionGeneration) vs \(session.generation), " +
                "endpoint \(acknowledgement.endpointClass) vs \(session.endpointClass)",
                category: .device
            )
            throw LocationInjectionError.injectionFailed("Clear acknowledgement does not match the active session")
        }
        if acknowledgementCheck == .endpointDiffers {
            Logger.info(
                "[Clear] Acknowledged over endpoint \(acknowledgement.endpointClass) " +
                "(session endpoint \(session.endpointClass)); a Clear ends simulation on the whole device",
                category: .device
            )
        }
        do {
            try generationTracker.completeClear(session)
        } catch {
            Logger.error("[Clear] Completion could not invalidate the session: \(error)", category: .device)
            throw LocationInjectionError.injectionFailed(
                "Clear completion could not invalidate the acknowledged session: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Location application

    /// Sends one location application to the device through the managed helper and
    /// returns the helper's acknowledgement. This is the only way production reaches
    /// the device (P2-3, audit #14, R-13): there is no subprocess fallback and no
    /// "process still running" success. An over-rate request queues with its
    /// application context and throws `.rateLimited`; its receipt follows as an event.
    private func applyViaPersistentBridge(
        _ request: LocationApplicationRequest,
        for device: Device,
        session: LocationBridgeSession,
        endpointClass: LocationEndpointClass
    ) async throws -> LocationProviderAcknowledgement {
        try request.coordinate.validated()
        try ArgumentSanitizer.validateDeviceUDID(device.id)

        guard await rateLimiter.checkRequest() else {
            let queuedRequest = QueuedLocationRequest(
                coordinate: request.coordinate,
                device: device,
                timestamp: Date(),
                priority: .normal
            )
            // Strategy-aware enqueue: latest-wins for joystick, sequential for routes.
            switch await requestQueue.enqueueWithStrategy(queuedRequest) {
            case .success:
                queuedApplicationContexts[queuedRequest.id] = QueuedApplicationContext(
                    request: request,
                    endpointClass: endpointClass,
                    session: session
                )
                let retainedRequestIDs = await requestQueue.queuedRequestIDs()
                queuedApplicationContexts = queuedApplicationContexts.filter {
                    retainedRequestIDs.contains($0.key)
                }
                startQueueProcessingIfNeeded()
                throw LocationInjectionError.rateLimited
            case .failure(let error):
                switch error {
                case .queueFull:
                    throw LocationInjectionError.injectionFailed("Update queue full. Slow down location changes.")
                case .priorityLimitExceeded(let priority):
                    throw LocationInjectionError.injectionFailed("Too many \(priority) priority requests. Please wait.")
                case .rateLimitExceeded(let priority):
                    throw LocationInjectionError.injectionFailed("Rate limit for \(priority) priority exceeded. Slow down.")
                }
            }
        }

        let startTime = Date()
        let acknowledgement = try await setLocationViaPersistentBridge(
            request.coordinate,
            for: device,
            requestID: request.id,
            sessionGeneration: session.generation
        )
        stats.recordSuccess(latencyMs: Date().timeIntervalSince(startTime) * 1000)
        return acknowledgement
    }

    /// Set location using the persistent bridge (high-performance mode)
    /// This reuses a long-running Python process for significantly reduced latency
    private func setLocationViaPersistentBridge(
        _ coordinate: LocationCoordinate,
        for device: Device,
        requestID: UUID,
        sessionGeneration: UInt64?
    ) async throws -> LocationProviderAcknowledgement {
        try await PersistentLocationBridge.shared.setLocation(
            coordinate,
            for: device,
            requestID: requestID,
            sessionGeneration: sessionGeneration
        )
    }

    // MARK: Queue Strategy & Metrics

    /// Set the queue processing strategy
    /// - Parameter strategy: Use `.latestWins` for joystick mode (responsive),
    ///                       `.sequential` for route simulation (complete)
    func setQueueStrategy(_ strategy: QueueProcessingStrategy) async {
        await requestQueue.setStrategy(strategy)
        Logger.info("Queue strategy set to: \(strategy.rawValue)", category: .device)
    }

    /// Get current queue processing strategy
    func getQueueStrategy() async -> QueueProcessingStrategy {
        await requestQueue.currentStrategy()
    }

    /// Get queue lag metrics for monitoring
    func getQueueLagMetrics() async -> QueueLagMetrics {
        await requestQueue.getLagMetrics()
    }

    /// Reset queue lag metrics
    func resetQueueLagMetrics() async {
        await requestQueue.resetLagMetrics()
    }

    // MARK: Queue Processing

    private func startQueueProcessingIfNeeded() {
        guard queueProcessingTask == nil else { return }
        queueProcessingTask = Task { [weak self] in
            guard let self else { return }
            await self.processQueue()
            await self.queueProcessingDidFinish()
        }
    }

    private func queueProcessingDidFinish() {
        queueProcessingTask = nil
    }

    /// Process queued location requests
    private func processQueue() async {
        // Prevent concurrent queue processing
        guard !(await requestQueue.processing()) else { return }
        await requestQueue.setProcessing(true)

        // Nothing below throws, so the flag is reset synchronously once the queue
        // drains. An unawaited `Task` reset raced the next enqueue: a request that
        // landed in the gap saw `processing == true` with no worker left and stranded.
        while await requestQueue.peek() != nil {
            // Wait for rate limiter to allow request
            _ = await rateLimiter.waitForAllowance()

            // Dequeue and process
            guard let queuedRequest = await requestQueue.dequeue() else { break }

            // Record queue time for lag metrics
            await requestQueue.recordProcessed(queuedAt: queuedRequest.timestamp)

            do {
                if let context = queuedApplicationContexts[queuedRequest.id] {
                    let acknowledgement = try await setLocationViaPersistentBridge(
                        queuedRequest.coordinate,
                        for: queuedRequest.device,
                        requestID: context.request.id,
                        sessionGeneration: context.session.generation
                    )
                    let receipt = try LocationApplicationAcknowledgementRouter.accept(
                        request: context.request,
                        provisionalSession: context.session,
                        acknowledgement: acknowledgement,
                        generationTracker: &generationTracker
                    )
                    queuedApplicationContexts.removeValue(forKey: queuedRequest.id)
                    emit(.receipt(receipt))
                } else {
                    // Every queued entry carries its application request (P2-3): one
                    // without it has no acknowledgement to wait for, so nothing is sent.
                    Logger.error("[Queue] Dropped a queued location without an application request", category: .device)
                    await requestQueue.finishInFlightRequest(queuedRequest.id)
                    continue
                }

                stats.recordSuccess(latencyMs: 0) // Queue processing doesn't track individual latency
            } catch PersistentLocationBridge.PersistentBridgeError.acknowledgedButUnconfirmed(let acknowledgement, let reason) {
                // P0-4: a queued point the provider applied but nothing confirmed. Its
                // receipt is device truth; the loss after it leaves the location uncertain.
                if let context = queuedApplicationContexts.removeValue(forKey: queuedRequest.id) {
                    for event in LocationApplicationAcknowledgementRouter.queuedUnconfirmedEvents(
                        request: context.request,
                        provisionalSession: context.session,
                        acknowledgement: acknowledgement,
                        reason: reason,
                        generationTracker: &generationTracker
                    ) {
                        emit(event)
                    }
                }
            } catch {
                // A queued application request owns a pending coordinator request:
                // dropping the failure silently leaves the application phase `.applying`
                // forever. Emit a failed receipt so the coordinator rejects it honestly.
                if let context = queuedApplicationContexts.removeValue(forKey: queuedRequest.id) {
                    emit(.receipt(LocationInjectionReceipt(
                        requestID: context.request.id,
                        session: context.session.sessionID,
                        coordinate: context.request.coordinate,
                        transport: context.request.target.transport,
                        endpointClass: context.endpointClass,
                        sessionGeneration: context.session.generation,
                        completedAt: Date(),
                        outcome: .failed(code: String(describing: error))
                    )))
                }
                Logger.debug("Failed to process queued location request: \(error)", category: .device, deviceUDID: queuedRequest.device.id, iosVersion: queuedRequest.device.productVersion)
            }

            await requestQueue.finishInFlightRequest(queuedRequest.id)
        }

        await requestQueue.setProcessing(false)
        // An enqueue that landed between the last peek and the flag reset saw
        // processing == true and spawned no worker: it would sit queued until the
        // next unrelated enqueue. Drain it now instead of stranding it.
        if await requestQueue.peek() != nil {
            await processQueue()
        }
    }

    private static func shortPythonError(_ result: String) -> String {
        if result.contains("Traceback") || result.contains("rsd_dependency") {
            return "Could not reach the tunnel. Start Tunnel again."
        }
        let lines = result.split(whereSeparator: \.isNewline).map(String.init)
        return lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? "pymobiledevice3 failed"
    }

    // MARK: Statistics

    func getStats() -> InjectionStats {
        return stats
    }

    func resetStats() {
        stats = InjectionStats()
    }

    // MARK: Private Methods

    /// Classifies provider (subprocess/helper) output into a typed injection error.
    /// Pure and testable: covers both the classic exception names and the
    /// pymobiledevice3 11.4x log-formatted wording observed live on iOS 27.2
    /// (2026-10-24): "No route to host", "ConnectionRefusedError … Connect call
    /// failed", and "Device not found: usbmux has no device matching udid".
    static func classifyProviderOutput(_ output: String) -> LocationInjectionError? {
        // The helper's single-tunnel-owner lane reports a dead app tunnel with this
        // marker. Checked first: the wrapped upstream text may contain other markers.
        if output.contains("TunnelEndpointUnavailable") {
            return .endpointUnreachable
        }
        if output.contains("InvalidServiceError") || output.contains("Unable to connect to Tunneld") {
            return .tunneldNotRunning
        }
        if output.contains("DeviceNotFoundError")
            || output.contains("usbmux has no device")
            || output.contains("Device not found") {
            return .deviceNotFound
        }
        if output.contains("DeveloperModeError") {
            return .developerModeRequired
        }
        if output.contains("402653150") {
            return .injectionFailed("DVT service unavailable. Ensure Developer Mode is enabled and device is trusted.")
        }
        if output.contains("ConnectionError") || output.contains("BrokenPipeError") {
            return .tunneldNotRunning
        }
        if output.contains("No route to host")
            || output.contains("Errno 65")
            || output.contains("ConnectionRefusedError")
            || output.contains("Connect call failed")
            || output.contains("Errno 61") {
            return .endpointUnreachable
        }
        if output.contains("Traceback") || output.contains("rsd_dependency") {
            return .injectionFailed("Could not reach the tunnel. Start Tunnel again.")
        }
        let lowercased = output.lowercased()
        if lowercased.contains("error") && !lowercased.contains("warning") {
            return .injectionFailed(shortPythonError(output))
        }
        return nil
    }
}
