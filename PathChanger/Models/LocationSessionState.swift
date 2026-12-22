//
//  LocationSessionState.swift
//  PathChanger
//
//  Created by Rovo Dev on 2026-09-12.
//

import Foundation

// MARK: - LocationMode

enum LocationMode: String, CaseIterable, Codable, Sendable {
    case teleport
    case jumpTeleport
    case twoSpot
    case multiSpot
    case joystick
}

// MARK: - LocationTransport

enum LocationTransport: String, Codable, Sendable {
    case usb
    case wifi
}

extension LocationTransport {
    /// The value exchanged with `scripts/location_bridge.py`: Swift sends it as
    /// the request's `connection_type` (pymobiledevice3/usbmux vocabulary) and
    /// the helper records it as `requested_transport` in `helper.json`. It is
    /// the CONNECTION KEY (which cached helper connection a request uses), not
    /// a measurement — what the phone was actually reached over is
    /// `MeasuredTransport`, parsed from the helper's `physical_transport`.
    /// The Swift raw values (`usb`/`wifi`) are NOT the wire vocabulary.
    var helperWireValue: String {
        switch self {
        case .usb: return "USB"
        case .wifi: return "Network"
        }
    }

    /// Parses a helper wire value. Case-insensitive; also accepts the Swift
    /// raw values so records written by older builds remain readable.
    init?(helperWireValue value: String) {
        switch value.lowercased() {
        case "usb": self = .usb
        case "network", "wifi": self = .wifi
        default: return nil
        }
    }
}

// MARK: - MeasuredTransport

/// The physical transport the helper MEASURED for the connection that carried
/// a command (`physical_transport` in its replies and `helper.json`). Only the
/// helper may produce it: `USB`/`Network` when the connection proves it (the
/// usbmux device's connection type, or a Wi-Fi-only lane), otherwise
/// `unknown`. Never derived from the request, the Preferred Connection, or a
/// lane name.
enum MeasuredTransport: String, Codable, Sendable {
    case usb
    case network
    case unknown

    /// The single parser for the helper's `physical_transport`. Anything the
    /// helper did not positively measure — missing, empty, `unknown`, or an
    /// unrecognised value — is `.unknown`, never a guess.
    init(helperWireValue value: String?) {
        switch value?.lowercased() {
        case "usb": self = .usb
        case "network": self = .network
        default: self = .unknown
        }
    }
}

// MARK: - LocationEndpointClass

enum LocationEndpointClass: String, Codable, Sendable {
    case unresolved
    case direct
    case remoteServiceDiscovery
}

struct LocationDVTChannel: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String

    static let usbLockdown = Self(rawValue: "usbLockdown")
    static let networkLockdown = Self(rawValue: "networkLockdown")
    /// Direct usbmux lane (USB or Network visibility) — the proven primary
    /// injection lane on iOS 17+ (live 2026-10-31). Python emits this string.
    static let usbmuxDirect = Self(rawValue: "usbmuxDirect")
    static let explicitRSD = Self(rawValue: "explicitRSD")
    static let nativeRSD = Self(rawValue: "nativeRSD")
    static let userspaceRSD = Self(rawValue: "userspaceRSD")
    /// Helper lane 4: userspace tunnel over a mobdev2 (Bonjour, TCP) lockdown, used
    /// when usbmux lists no device (live 2026-11-01). Python emits this string.
    static let mobdev2RSD = Self(rawValue: "mobdev2RSD")
    /// Helper remote pairing lane: userspace tunnel over a RemotePairing service found
    /// by Bonjour at any Wi-Fi address, no usbmuxd (live read-only 2026-11-02). Python
    /// emits this string.
    static let remotePairingRSD = Self(rawValue: "remotePairingRSD")
    static let managedTunneldRSD = Self(rawValue: "managedTunneldRSD")

    var isSupported: Bool {
        Self.supportedChannels.contains(self)
    }

    /// The helper reaches the phone over Bonjour on this lane. Its link-local tunnel ends
    /// shortly after the app that launched the helper quits (live 2026-11-03: 0.85 s), so
    /// a location held on it does not survive Preserve and Quit.
    var endsWithTheLaunchingApp: Bool {
        self == .remotePairingRSD || self == .mobdev2RSD
    }

    var endpointClass: LocationEndpointClass? {
        switch self {
        case .usbLockdown, .networkLockdown, .usbmuxDirect:
            return .direct
        case .explicitRSD, .nativeRSD, .userspaceRSD, .mobdev2RSD, .remotePairingRSD, .managedTunneldRSD:
            return .remoteServiceDiscovery
        default:
            return nil
        }
    }

    private static let supportedChannels: Set<Self> = [
        .usbLockdown, .networkLockdown, .usbmuxDirect, .explicitRSD,
        .nativeRSD, .userspaceRSD, .mobdev2RSD, .remotePairingRSD, .managedTunneldRSD,
    ]

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct LocationProviderAcknowledgement: Equatable, Sendable {
    let requestID: UUID
    let sessionGeneration: UInt64
    /// The requested connection key (see `LocationTransport.helperWireValue`).
    let physicalTransport: LocationTransport
    /// What the helper measured; `.unknown` unless the reply proved it.
    let measuredTransport: MeasuredTransport
    let channel: LocationDVTChannel
    let endpointClass: LocationEndpointClass

    init?(
        requestID: UUID,
        sessionGeneration: UInt64,
        physicalTransport: LocationTransport,
        measuredTransport: MeasuredTransport = .unknown,
        channel: LocationDVTChannel,
        endpointClass: LocationEndpointClass
    ) {
        guard channel.isSupported, channel.endpointClass == endpointClass else { return nil }
        self.requestID = requestID
        self.sessionGeneration = sessionGeneration
        self.physicalTransport = physicalTransport
        self.measuredTransport = measuredTransport
        self.channel = channel
        self.endpointClass = endpointClass
    }
}

// MARK: - LocationSessionIdentity

struct LocationSessionIdentity: Equatable, Sendable {
    let stableDeviceID: String
    let transport: LocationTransport
    let endpointClass: LocationEndpointClass
    let generation: UInt64
}

// MARK: - LocationInjectionOutcome

enum LocationInjectionOutcome: Equatable, Sendable {
    case applied
    case queued
    case failed(code: String)
}

// MARK: - LocationInjectionReceipt

struct LocationInjectionReceipt: Equatable, Sendable {
    let requestID: UUID
    let session: UUID
    let coordinate: LocationCoordinate
    /// The requested connection key the receipt was matched under.
    let transport: LocationTransport
    /// What the helper measured for this receipt; the GUI's connection truth.
    let measuredTransport: MeasuredTransport
    let actualChannel: LocationDVTChannel?
    let endpointClass: LocationEndpointClass
    let sessionGeneration: UInt64
    let completedAt: Date
    let outcome: LocationInjectionOutcome

    init(
        requestID: UUID,
        session: UUID,
        coordinate: LocationCoordinate,
        transport: LocationTransport = .usb,
        measuredTransport: MeasuredTransport = .unknown,
        actualChannel: LocationDVTChannel? = nil,
        endpointClass: LocationEndpointClass = .direct,
        sessionGeneration: UInt64 = 1,
        completedAt: Date,
        outcome: LocationInjectionOutcome
    ) {
        self.requestID = requestID
        self.session = session
        self.coordinate = coordinate
        self.transport = transport
        self.measuredTransport = measuredTransport
        self.actualChannel = actualChannel
        self.endpointClass = endpointClass
        self.sessionGeneration = sessionGeneration
        self.completedAt = completedAt
        self.outcome = outcome
    }

    init(
        session: UUID,
        acknowledgedCoordinate: LocationCoordinate,
        acknowledgement: LocationProviderAcknowledgement,
        completedAt: Date,
        outcome: LocationInjectionOutcome
    ) {
        self.init(
            requestID: acknowledgement.requestID,
            session: session,
            coordinate: acknowledgedCoordinate,
            transport: acknowledgement.physicalTransport,
            measuredTransport: acknowledgement.measuredTransport,
            actualChannel: acknowledgement.channel,
            endpointClass: acknowledgement.endpointClass,
            sessionGeneration: acknowledgement.sessionGeneration,
            completedAt: completedAt,
            outcome: outcome
        )
    }
}

// MARK: - LocationConnectionPhase

enum LocationConnectionPhase: Equatable, Sendable {
    case unavailable
    case ready(identity: LocationSessionIdentity)
    case reconnecting(previousGeneration: UInt64?, attempt: Int)
    case failed(String)
}

// MARK: - LocationApplicationPhase

extension LocationConnectionPhase {
    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

enum LocationApplicationPhase: Equatable, Sendable {
    case idle
    case applying(requestID: UUID, coordinate: LocationCoordinate)
    case active(receipt: LocationInjectionReceipt)
    case uncertain(lastReceipt: LocationInjectionReceipt?, reason: String)
    case lost(String)
    case clearing
    case failed(String)
    
    var isActive: Bool {
        if case .active = self {
            return true
        }
        return false
    }
}

// MARK: - LocationMovementPhase

enum LocationMovementPhase: Equatable, Sendable {
    case idle
    case moving(LocationMode)
    case paused(LocationMode)
    case completed(LocationMode)
}

// MARK: - LocationSessionState

struct LocationSessionState: Equatable, Sendable {
    var desiredLocation: LocationCoordinate?
    /// AUD2-2b: a pick made while a reply was out, after that reply left `desiredLocation`
    /// as the point the phone may hold. Shown and movable; only Move sends it, never recovery.
    var stagedPick: LocationCoordinate?
    var lastAcknowledgedReceipt: LocationInjectionReceipt?
    var connection: LocationConnectionPhase = .unavailable
    var application: LocationApplicationPhase = .idle
    var movement: LocationMovementPhase = .idle
    /// While `.applying`: the receipt that was active when this application began, i.e.
    /// the location still held on the device until the new receipt replaces it. Nil when
    /// the previous phase was not `.active` (a failed step, a loss, a first application):
    /// then nothing is known to be held (review 2026-11-01).
    var heldWhileApplying: LocationInjectionReceipt? = nil
}

// MARK: - LocationInjectionTarget

struct LocationInjectionTarget: Equatable, Sendable {
    let stableDeviceID: String
    let transport: LocationTransport
}

// MARK: - LocationApplicationRequest

struct LocationApplicationRequest: Equatable, Sendable {
    let id: UUID
    let target: LocationInjectionTarget
    let coordinate: LocationCoordinate
    let mode: LocationMode
    /// The coordinator's session generation when the request was made. The bridge
    /// never acknowledges on an older one: after a loss the coordinator moves ahead
    /// first, and a bridge left behind made every reapply "stale" (review 2026-11-01).
    var sessionGeneration: UInt64? = nil
}

// MARK: - Quit Policy

enum LocationQuitChoice: Equatable, Sendable {
    case clearAndQuit
    case preserveAndQuit
    case cancel
}

enum LocationQuitPreparationResult: Equatable, Sendable {
    case terminate
    case cancel
    case failed(String)
    /// Fix A: Clear and Quit's Clear was not sent (no connection); the phone may keep the spoofed location.
    case clearNotSent(String)
}

@MainActor
protocol LocationTerminationHandling: AnyObject {
    var requiresLocationQuitDecision: Bool { get }
    /// The held location rides a connection that ends shortly after PathChanger quits, so
    /// Preserve and Quit cannot keep it (the Quit dialog says so).
    var preservedLocationEndsAfterQuit: Bool { get }
    func prepareForQuitWithoutLocation() async -> LocationQuitPreparationResult
    func prepareForQuit(_ choice: LocationQuitChoice) async -> LocationQuitPreparationResult
}

/// The Quit dialog's message for a held location.
enum LocationQuitDialogText {
    static func messageKey(preservedLocationEndsAfterQuit: Bool) -> String {
        preservedLocationEndsAfterQuit ? "quit.location.message.endsAfterQuit" : "quit.location.message"
    }
}

/// Captures session generations before an async Stop-close / Retry-Disconnect await so a
/// late completion never clobbers a newer connection, Move, Clear, or intervening loss,
/// while a pre-Stop in-flight apply receipt arriving before close finishes still allows
/// the confirmed Stop close to end the location (BL-012 / AUDIT-10).
struct StopCloseSnapshot: Equatable, Sendable {
    let operationGeneration: UInt64
    let supersedeGeneration: UInt64
    let selectedDeviceID: String?
    let readySession: LocationSessionIdentity?

    func isStillCurrent(
        operationGeneration: UInt64,
        supersedeGeneration: UInt64,
        selectedDeviceID: String?,
        readySession: LocationSessionIdentity?
    ) -> Bool {
        operationGeneration == self.operationGeneration
            && supersedeGeneration == self.supersedeGeneration
            && selectedDeviceID == self.selectedDeviceID
            && Self.sessionMatches(captured: self.readySession, current: readySession)
    }

    private static func sessionMatches(
        captured: LocationSessionIdentity?,
        current: LocationSessionIdentity?
    ) -> Bool {
        switch (captured, current) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            guard lhs.stableDeviceID == rhs.stableDeviceID,
                  lhs.transport == rhs.transport,
                  lhs.generation == rhs.generation else {
                return false
            }
            // A pre-Stop pending receipt may refine a provisional `.unresolved` endpoint class
            // to a concrete class on the same (device, transport, generation) session.
            return lhs.endpointClass == rhs.endpointClass || lhs.endpointClass == .unresolved
        default:
            return false
        }
    }
}

/// The map pin for the location being simulated, separate from the target pin: spoofed when
/// the device holds it (a current applied receipt), uncertain when it was applied but the
/// session that holds it is lost or not confirmed, staged when it is only planned and
/// nothing was sent, such as the last spot a Clear left behind.
struct LocationMarker: Equatable {
    enum Style: Equatable {
        case spoofed
        case uncertain
        case staged
    }

    let coordinate: LocationCoordinate
    let style: Style

    var accessibilityLabel: String {
        switch style {
        case .spoofed: return "Spoofed location"
        case .uncertain: return "Location uncertain"
        case .staged: return "Staged location"
        }
    }

    /// The applied point when there is one; else the last acknowledged point the phone may
    /// still hold (uncertain); else the start a Clear staged (where the next Move leaves
    /// from, also once a Two-Spot destination is picked); else the selected point. Nil when
    /// there is nothing to mark.
    static func resolve(
        applied: LocationCoordinate?,
        uncertain: LocationCoordinate? = nil,
        stagedStart: LocationCoordinate?,
        desired: LocationCoordinate?
    ) -> LocationMarker? {
        if let applied { return LocationMarker(coordinate: applied, style: .spoofed) }
        if let uncertain { return LocationMarker(coordinate: uncertain, style: .uncertain) }
        return (stagedStart ?? desired).map { LocationMarker(coordinate: $0, style: .staged) }
    }
}

/// A Clear that keeps Move blocked: one still running, or one PathChanger could not confirm.
enum LocationClearBlock: Equatable {
    case clearInProgress
    case clearUnresolved
}

struct HelperDeviceConnection: Equatable, Sendable {
    let helperPID: Int32
    let channel: String
    /// The helper replaced a stalled connection; any location held on it ended.
    var replaced: Bool = false
}

enum HelperConnectionStatus: Equatable, Sendable {
    case connected
    case notConnected(String)
}

extension LocationStatusPresentation {
    /// One formatter for every build: creating one cost more than the rest of the build
    /// (a live sample, 2026-11-03). ISO8601DateFormatter is thread-safe.
    static let acknowledgedTimeFormatter = ISO8601DateFormatter()

    static let statusFallbacks: [String: String] = [
        "location.status.connection.unavailable": "Unavailable",
        "location.status.connection.ready.usb": "Ready over USB",
        "location.status.connection.ready.wifi": "Ready over Wi-Fi",
        "location.status.connection.ready.unknown": "Ready · transport unknown",
        "location.status.connection.reconnecting": "Reconnecting",
        "location.status.connection.failed": "Lost",
        "location.status.application.idle": "Idle",
        "location.status.application.applying": "Applying",
        "location.status.application.active.spoofing": "Active / Held",
        "location.status.application.active.uncertain": "Uncertain",
        "location.status.application.uncertain": "Uncertain",
        "location.status.application.lost": "Lost",
        "location.status.application.clearing": "Clearing",
        "location.status.application.failed": "Failed",
        "location.status.movement.idle": "Idle",
        "location.status.movement.moving": "Moving",
        "location.status.movement.paused": "Paused",
        "location.status.movement.completed": "Completed"
    ]

    static func localizedStatus(_ key: String, comment: String) -> String {
        let localized = NSLocalizedString(key, comment: comment)
        return localized == key ? (statusFallbacks[key] ?? key) : localized
    }

    static func isBusy(_ phase: LocationApplicationPhase) -> Bool {
        if case .applying = phase { return true }; if case .clearing = phase { return true }; return false
    }

    static func transportName(_ value: LocationTransport) -> String { value == .usb ? "USB" : "Wi-Fi" }

    static func measuredTransportName(_ value: MeasuredTransport) -> String {
        switch value {
        case .usb: return "USB"
        case .network: return "Wi-Fi"
        case .unknown: return "unknown"
        }
    }
}
