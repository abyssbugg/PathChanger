import Foundation

enum LocationBridgeEvent: Equatable, Sendable {
    case sessionReady(LocationSessionIdentity)
    case sessionLost(LocationSessionIdentity?, reason: String)
    case processTerminated(exitCode: Int32)
    case receipt(LocationInjectionReceipt)
}

protocol LocationInjecting: Sendable {
    func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt
    func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws
    func adoptManagedSession(
        receipt: LocationInjectionReceipt,
        stableDeviceID: String
    ) async throws
    /// Undo an `adoptManagedSession` the app then refused (a Clear or Move began while
    /// the adoption was out). Forgets only the session that receipt installed.
    func abandonAdoptedSession(_ receipt: LocationInjectionReceipt, stableDeviceID: String) async
    func events() async -> AsyncStream<LocationBridgeEvent>
}

extension LocationInjecting {
    func adoptManagedSession(
        receipt: LocationInjectionReceipt,
        stableDeviceID: String
    ) async throws {}

    func abandonAdoptedSession(_ receipt: LocationInjectionReceipt, stableDeviceID: String) async {}

    func events() async -> AsyncStream<LocationBridgeEvent> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }
}

/// AUD2-2: `set_location` failed after the provider may have applied it. The helper could
/// not record its session ownership and replied `location_may_be_active: true`
/// (scripts/location_bridge.py): the phone may hold the point, so the location is uncertain.
struct LocationMayBeActiveError: LocalizedError, Equatable, Sendable {
    let detail: String

    var errorDescription: String? {
        "The iPhone may hold the location, but PathChanger could not record it (\(detail)). The location is uncertain."
    }
}

extension PersistentBridgeWireResponse {
    /// The error a failed `set_location` reply throws: the helper's warning wins.
    @MainActor var setLocationFailure: Error {
        if locationMayBeActive == true { return LocationMayBeActiveError(detail: error ?? "Unknown error") }
        return PersistentLocationBridge.commandFailure(error: error, code: code)
    }
}

extension LocationBridgeEvent {
    /// The event a failed queued (rate-limited) point reports. A point the phone may hold
    /// (AUD2-2) is a loss: uncertain and no longer pending, as for an unconfirmed
    /// acknowledgement. Any other failure is a failed receipt the coordinator rejects.
    static func queuedFailure(
        _ error: Error,
        request: LocationApplicationRequest,
        session: LocationBridgeSession,
        endpointClass: LocationEndpointClass,
        completedAt: Date = Date()
    ) -> LocationBridgeEvent {
        if let mayBeActive = error as? LocationMayBeActiveError {
            return .sessionLost(nil, reason: mayBeActive.detail)
        }
        return .receipt(LocationInjectionReceipt(
            requestID: request.id,
            session: session.sessionID,
            coordinate: request.coordinate,
            transport: request.target.transport,
            endpointClass: endpointClass,
            sessionGeneration: session.generation,
            completedAt: completedAt,
            outcome: .failed(code: String(describing: error))
        ))
    }
}
