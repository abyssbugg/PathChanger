import XCTest
import AppKit
import SwiftUI
@testable import PathChanger

@MainActor
final class LocationStatusPresentationTests: XCTestCase {
    private let coordinate = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private let session = LocationSessionIdentity(stableDeviceID: "private-udid", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 7)

    func testConnectedTransportDoesNotImplySpoofing() {
        var state = LocationSessionState(desiredLocation: coordinate)
        state.connection = .ready(identity: session)
        let presentation = LocationStatusPresentation(state: state, deviceVisible: true)
        // P0-1: the session's transport is the requested key; nothing has been
        // measured until a receipt arrives, so the label says so.
        XCTAssertEqual(presentation.connectionLabel, "Ready · transport unknown")
        XCTAssertEqual(presentation.applicationLabel, "Idle")
        XCTAssertFalse(presentation.isSpoofing)
        XCTAssertEqual(presentation.appliedCoordinateLabel, "—")
        XCTAssertEqual(presentation.desiredCoordinateLabel, coordinate.formattedShort)
    }

    func testOnlyCurrentGenerationAppliedReceiptCanSaySpoofing() {
        let requestID = UUID()
        let receipt = LocationInjectionReceipt(requestID: requestID, session: UUID(), coordinate: coordinate, transport: .wifi, endpointClass: .remoteServiceDiscovery, sessionGeneration: 7, completedAt: Date(timeIntervalSince1970: 1), outcome: .applied)
        var state = LocationSessionState(desiredLocation: coordinate, lastAcknowledgedReceipt: receipt, connection: .ready(identity: session), application: .active(receipt: receipt), movement: .completed(.multiSpot))
        var presentation = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertTrue(presentation.isSpoofing)
        XCTAssertEqual(presentation.applicationLabel, "Active / Held")
        XCTAssertEqual(presentation.movementLabel, "Completed")
        XCTAssertEqual(presentation.appliedCoordinateLabel, coordinate.formattedShort)
        state.connection = .ready(identity: LocationSessionIdentity(stableDeviceID: "private-udid", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 8))
        presentation = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertFalse(presentation.isSpoofing)
        XCTAssertEqual(presentation.appliedCoordinateLabel, "Uncertain")
    }

    func testApplyingMovingPausedReconnectingLostClearingAndFailedLabelsAreExplicit() {
        var state = LocationSessionState(desiredLocation: coordinate)
        state.application = .applying(requestID: UUID(), coordinate: coordinate)
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Applying")
        state.application = .clearing
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Clearing")
        state.application = .failed("queue_overflow")
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Failed")
        state.connection = .reconnecting(previousGeneration: 7, attempt: 2)
        state.application = .uncertain(lastReceipt: nil, reason: "transport loss")
        var p = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertEqual(p.connectionLabel, "Reconnecting")
        XCTAssertEqual(p.applicationLabel, "Uncertain")
        state.connection = .failed("lost")
        p = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertEqual(p.connectionLabel, "Lost")
        state.movement = .moving(.joystick)
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).movementLabel, "Moving")
        state.movement = .paused(.joystick)
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).movementLabel, "Paused")
    }

    func testAMovementStepKeepsTheHeldLocationShownWhileItsUpdateIsInFlight() {
        // Live 2026-11-01: every route/joystick step set Applying, so Location flipped
        // Applying <-> Active / Held, the Applied chip vanished and the pin jumped, up to
        // five times a second. While a step is in flight the last acknowledged location
        // is still held on a healthy session.
        let receipt = LocationInjectionReceipt(requestID: UUID(), session: UUID(), coordinate: coordinate, transport: .wifi, endpointClass: .remoteServiceDiscovery, sessionGeneration: 7, completedAt: Date(timeIntervalSince1970: 1), outcome: .applied)
        let next = LocationCoordinate(latitude: 35.6763, longitude: 139.6504)
        var state = LocationSessionState(desiredLocation: next, lastAcknowledgedReceipt: receipt, connection: .ready(identity: session), application: .applying(requestID: UUID(), coordinate: next), movement: .moving(.twoSpot), heldWhileApplying: receipt)

        let p = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertTrue(p.isSpoofing)
        XCTAssertEqual(p.applicationLabel, "Active / Held")
        XCTAssertEqual(p.appliedCoordinate, coordinate)
        XCTAssertEqual(p.appliedCoordinateLabel, coordinate.formattedShort)
        XCTAssertFalse(p.canApply, "a request in flight still blocks a second Apply")

        // After a failed step the helper closed the connection and the location ended:
        // a retry must not show the old receipt as held (review 2026-11-01).
        state.heldWhileApplying = nil
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Applying")
        XCTAssertFalse(LocationStatusPresentation(state: state, deviceVisible: true).isSpoofing)
        // The first application (nothing held yet) still says Applying.
        state.lastAcknowledgedReceipt = nil
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Applying")
        // A held receipt from an older session proves nothing.
        state.lastAcknowledgedReceipt = receipt
        state.heldWhileApplying = receipt
        state.connection = .ready(identity: LocationSessionIdentity(stableDeviceID: "private-udid", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 8))
        XCTAssertEqual(LocationStatusPresentation(state: state, deviceVisible: true).applicationLabel, "Applying")
    }

    func testDiagnosticsRedactStableIdentifierAndExposeSafeMetadata() {
        var state = LocationSessionState(desiredLocation: coordinate, connection: .ready(identity: session))
        let receipt = LocationInjectionReceipt(requestID: UUID(uuidString: "00000000-0000-0000-0000-00000000ABCD")!, session: UUID(), coordinate: coordinate, transport: .wifi, endpointClass: .remoteServiceDiscovery, sessionGeneration: 7, completedAt: Date(), outcome: .applied)
        state.lastAcknowledgedReceipt = receipt
        let p = LocationStatusPresentation(state: state, deviceVisible: true)
        XCTAssertFalse(p.sessionDiagnostic.contains("private-udid"))
        XCTAssertTrue(p.sessionDiagnostic.contains("Device-"))
        XCTAssertTrue(p.sessionDiagnostic.contains("Wi-Fi"))
        XCTAssertTrue(p.sessionDiagnostic.contains("generation 7"))
        XCTAssertTrue(p.sessionDiagnostic.contains("ABCD"))
    }

    func testGUIExposesStableLocationAccessibilityIdentifiers() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            "PathChanger/UI/ContentView.swift",
            "PathChanger/UI/ModeContextCard.swift",
            "PathChanger/UI/OrganicChrome.swift",
            "PathChanger/UI/StopTravelCardText.swift"
        ]
        let source = try paths.map { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }.joined()
        for identifier in [
            "location.mode.teleport", "location.mode.jump", "location.mode.twoSpot",
            "location.mode.multiSpot", "location.mode.joystick", "location.action.apply",
            "location.action.pauseMovement", "location.action.stopMovement", "location.action.clear",
            "location.status.connection", "location.status.application", "location.status.movement",
            "location.status.coordinate"
        ] {
            XCTAssertTrue(source.contains(identifier), "Missing accessibility identifier: \(identifier)")
        }
    }

    // MARK: Map location marker (PRODUCT_REQUIREMENTS 5.2)

    func testMarkerIsSpoofedOnlyForAnAppliedCoordinate() {
        let other = LocationCoordinate(latitude: 1, longitude: 2)
        XCTAssertEqual(
            LocationMarker.resolve(applied: coordinate, stagedStart: other, desired: other),
            LocationMarker(coordinate: coordinate, style: .spoofed)
        )
        XCTAssertEqual(LocationMarker(coordinate: coordinate, style: .spoofed).accessibilityLabel, "Spoofed location")
    }

    func testMarkerIsStagedWhenNothingIsApplied() {
        let other = LocationCoordinate(latitude: 1, longitude: 2)
        // A Clear's staged start is where the next Move leaves from; it wins over a
        // picked Two-Spot destination.
        XCTAssertEqual(
            LocationMarker.resolve(applied: nil, stagedStart: coordinate, desired: other),
            LocationMarker(coordinate: coordinate, style: .staged)
        )
        XCTAssertEqual(
            LocationMarker.resolve(applied: nil, stagedStart: nil, desired: other),
            LocationMarker(coordinate: other, style: .staged)
        )
        XCTAssertEqual(LocationMarker(coordinate: other, style: .staged).accessibilityLabel, "Staged location")
    }

    func testNoMarkerWithoutAnyCoordinate() {
        XCTAssertNil(LocationMarker.resolve(applied: nil, stagedStart: nil, desired: nil))
    }

    func testClearIsDisabledWhenOnlyAStagedPointExists() {
        var state = LocationSessionState(desiredLocation: coordinate)
        state.connection = .ready(identity: session)
        XCTAssertFalse(LocationStatusPresentation(state: state, deviceVisible: true).canClear,
                       "a staged point is not on the device; there is nothing to clear")
        XCTAssertTrue(LocationStatusPresentation(state: state, deviceVisible: true).canApply)
    }

    // MARK: Review 2026-11-02

    func testAnAppliedButUnconfirmedPointIsMarkedUncertainNotStaged() {
        let other = LocationCoordinate(latitude: 1, longitude: 2)
        XCTAssertEqual(
            LocationMarker.resolve(applied: nil, uncertain: coordinate, stagedStart: other, desired: other),
            LocationMarker(coordinate: coordinate, style: .uncertain)
        )
        XCTAssertEqual(
            LocationMarker.resolve(applied: other, uncertain: coordinate, stagedStart: nil, desired: nil),
            LocationMarker(coordinate: other, style: .spoofed),
            "a current applied receipt wins"
        )
        XCTAssertEqual(LocationMarker(coordinate: coordinate, style: .uncertain).accessibilityLabel, "Location uncertain")
    }

    func testWaitingForTheLostPhoneReadsReconnectingAndOffersClear() {
        let receipt = LocationInjectionReceipt(requestID: UUID(), session: UUID(), coordinate: coordinate, transport: .wifi, endpointClass: .remoteServiceDiscovery, sessionGeneration: 7, completedAt: Date(timeIntervalSince1970: 1), outcome: .applied)
        let state = LocationSessionState(desiredLocation: coordinate, lastAcknowledgedReceipt: receipt, connection: .failed("lost"), application: .uncertain(lastReceipt: receipt, reason: "lost"))

        let waiting = LocationStatusPresentation(state: state, deviceVisible: false, isAwaitingAutomaticReconnect: true)
        XCTAssertEqual(waiting.connectionLabel, "Reconnecting")
        XCTAssertTrue(waiting.canClear, "Clear stops the wait")
        XCTAssertFalse(waiting.canMove)

        let notWaiting = LocationStatusPresentation(state: state, deviceVisible: false)
        XCTAssertEqual(notWaiting.connectionLabel, "Lost")
        XCTAssertFalse(notWaiting.canClear)
    }

    func testATunnelErrorIsShownBeforeTheReconnectNotice() {
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, automaticReconnectNotice: "Reconnecting…", tunnelError: "Tunnel failed"),
            TunnelNotice(text: "Tunnel failed\nReconnecting…", isError: true)
        )
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, automaticReconnectNotice: nil, tunnelError: "Tunnel failed"),
            TunnelNotice(text: "Tunnel failed", isError: true)
        )
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, automaticReconnectNotice: "Reconnecting…", tunnelError: nil),
            TunnelNotice(text: "Reconnecting…", isError: false)
        )
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: true, automaticReconnectNotice: "Reconnecting…", tunnelError: "Tunnel failed"),
            TunnelNotice(text: TunnelNotice.waitingForDeviceText, isError: false)
        )
        XCTAssertNil(TunnelNotice.resolve(isWaitingForDevice: false, automaticReconnectNotice: nil, tunnelError: nil))
    }

    /// Live 2026-11-03: after a health failure the pill read "Tunnel error" with nothing
    /// reconnecting. While PathChanger reopens the tunnel itself it says so, not Error.
    func testAnAutomaticTunnelReconnectReadsReconnectingNotError() {
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: true, isTunnelReconnecting: true,
                                 automaticReconnectNotice: nil, tunnelError: "Health check failed"),
            TunnelNotice(text: TunnelNotice.tunnelReconnectingText, isError: false)
        )
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, isTunnelReconnecting: true,
                                 automaticReconnectNotice: "Reapplying…", tunnelError: "Health check failed"),
            TunnelNotice(text: "\(TunnelNotice.tunnelReconnectingText)\nReapplying…", isError: false)
        )

        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: false, isStarting: false, isRunning: false,
                                               isError: true, isAutoReconnecting: true), .reconnecting)
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: true, isStarting: true, isRunning: false,
                                               isError: false, isAutoReconnecting: true), .reconnecting)
        XCTAssertEqual(TunnelPillPhase.reconnecting.label, "Reconnecting…")
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: false, isStarting: false, isRunning: true,
                                               isError: false, isAutoReconnecting: true), .live)
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: false, isStarting: false, isRunning: false,
                                               isError: true, isAutoReconnecting: false), .error)
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: true, isStarting: true, isRunning: false,
                                               isError: false, isAutoReconnecting: false), .waitingForDevice)
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: false, isStarting: true, isRunning: false,
                                               isError: false, isAutoReconnecting: false), .connecting)
        XCTAssertEqual(TunnelPillPhase.resolve(isWaitingForDevice: false, isStarting: false, isRunning: false,
                                               isError: false, isAutoReconnecting: false), .stopped)
        XCTAssertEqual(TunnelPillPhase.error.label, "Reconnect tunnel")
        XCTAssertEqual(TunnelPillPhase.live.label, "Tunnel live")
        XCTAssertEqual(TunnelPillPhase.stopped.label, "Start tunnel")
        XCTAssertEqual(TunnelPillPhase.connecting.label, "Connecting…")
        XCTAssertEqual(TunnelPillPhase.waitingForDevice.label, "Waiting for iPhone…")
    }

    /// Review 2026-11-03 issue 2: the retries never end, so a persistent refusal hidden
    /// behind "Reconnecting…" stayed invisible for hours (the 2026-11-02 open item).
    func testTheLastReconnectAttemptsErrorShowsUnderTheReconnectingNotice() {
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, isTunnelReconnecting: true,
                                 lastReconnectAttemptError: "ConnectionTerminatedError: refused",
                                 automaticReconnectNotice: nil, tunnelError: "Health check failed"),
            TunnelNotice(text: "\(TunnelNotice.tunnelReconnectingText)\nLast attempt: ConnectionTerminatedError: refused",
                         isError: true)
        )
        XCTAssertEqual(
            TunnelNotice.resolve(isWaitingForDevice: false, isTunnelReconnecting: true,
                                 lastReconnectAttemptError: "refused",
                                 automaticReconnectNotice: "Reapplying…", tunnelError: nil),
            TunnelNotice(text: "\(TunnelNotice.tunnelReconnectingText)\nLast attempt: refused\nReapplying…",
                         isError: true)
        )
        XCTAssertTrue(TunnelNotice.tunnelReconnectingText.contains("keeps trying"),
                      "the notice says it retries until stopped")
        XCTAssertTrue(TunnelNotice.tunnelReconnectingText.contains("tunnel button"),
                      "the notice says how to stop it")
    }

    /// Review 2026-11-03 issue 1: between attempts the pill offered only Start, and was
    /// disabled once discovery dropped the lost phone; nothing could stop the reconnect.
    func testWhileReconnectingThePillStopsTheReconnectAndStaysEnabled() {
        // G5 U3 H5: with a held location to end, Stop Reconnecting asks first; without one it stops directly.
        for isStarting in [false, true] {
            for isWaiting in [false, true] {
                XCTAssertEqual(
                    TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: true,
                                             isWaitingForDevice: isWaiting, isStarting: isStarting,
                                             isAutoReconnecting: true),
                    .confirmStopReconnecting, "held location, starting \(isStarting) waiting \(isWaiting)"
                )
                XCTAssertEqual(
                    TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                             isWaitingForDevice: isWaiting, isStarting: isStarting,
                                             isAutoReconnecting: true),
                    .stopReconnecting, "no held location, starting \(isStarting) waiting \(isWaiting)"
                )
            }
        }
        XCTAssertTrue(TunnelPillAction.isEnabled(hasSelectedDevice: false, isWaitingForDevice: false,
                                                 isAutoReconnecting: true))
        // Unchanged outside a reconnect.
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: true, requiresLocationQuitDecision: true,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: true), .confirmStop)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: true, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: false), .stop)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: true, isStarting: true,
                                                isAutoReconnecting: false), .stop)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: false), .start)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: true,
                                                isAutoReconnecting: false), .none)
        XCTAssertFalse(TunnelPillAction.isEnabled(hasSelectedDevice: false, isWaitingForDevice: false,
                                                  isAutoReconnecting: false))
        XCTAssertTrue(TunnelPillAction.isEnabled(hasSelectedDevice: false, isWaitingForDevice: true,
                                                 isAutoReconnecting: false))
        XCTAssertTrue(TunnelPillAction.isEnabled(hasSelectedDevice: true, isWaitingForDevice: false,
                                                 isAutoReconnecting: false))
    }

    // MARK: - Reconnect split (owner decision 2026-11-03)

    /// The tunnel pill owns the tunnel: after a tunnel error it reconnects the tunnel
    /// (the location area no longer does).
    func testAFailedTunnelOffersReconnectTunnelOnThePill() {
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: true,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: false, isError: true), .reconnect)
        XCTAssertEqual(TunnelPillPhase.error.label, "Reconnect tunnel")
        // An automatic reconnect, a wait, a start in flight or a live tunnel keep their action.
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: true, isError: true), .stopReconnecting)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: true, isStarting: true,
                                                isAutoReconnecting: false, isError: true), .stop)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: true,
                                                isAutoReconnecting: false, isError: true), .none)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: true, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: false, isError: true), .stop)
        XCTAssertEqual(TunnelPillAction.resolve(isRunning: false, requiresLocationQuitDecision: false,
                                                isWaitingForDevice: false, isStarting: false,
                                                isAutoReconnecting: false, isError: false), .start)
    }

    /// The location area offers only Reapply location, disabled with a plain reason.
    func testReapplyLocationSaysWhyItIsDisabled() {
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: nil,
                                                isTunnelLive: false, hasHeldLocation: true),
            .unavailable(reason: "Connect first: the tunnel is not live")
        )
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: nil,
                                                isTunnelLive: true, hasHeldLocation: false),
            .unavailable(reason: "Nothing to reapply: no location is held")
        )
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: nil,
                                                isTunnelLive: false, hasHeldLocation: false),
            .unavailable(reason: "Connect first: the tunnel is not live"),
            "the connection comes first: without it nothing can be reapplied"
        )
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: .clearInProgress,
                                                isTunnelLive: true, hasHeldLocation: true),
            .unavailable(reason: "Clearing the location: wait for Clear to finish")
        )
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: .clearUnresolved,
                                                isTunnelLive: true, hasHeldLocation: true),
            .unavailable(reason: "PathChanger could not confirm the last Clear: press Clear again")
        )
        XCTAssertEqual(
            LocationReapplyAvailability.resolve(isReapplying: true, clearBlock: nil,
                                                isTunnelLive: true, hasHeldLocation: true),
            .unavailable(reason: "Reapplying the location…")
        )
        let available = LocationReapplyAvailability.resolve(isReapplying: false, clearBlock: nil,
                                                            isTunnelLive: true, hasHeldLocation: true)
        XCTAssertEqual(available, .available)
        XCTAssertTrue(available.isAvailable)
        XCTAssertNil(available.disabledReason)
        XCTAssertEqual(LocationReapplyAvailability.unavailable(reason: "x").disabledReason, "x")
    }

    /// Reapply location is offered where the held location may not be on the phone: a
    /// failed connection, or an uncertain or lost location. A held location on a ready
    /// connection needs no reapply.
    func testReapplyLocationIsOfferedOnlyWhenTheLocationMayNotBeOnThePhone() {
        let session = LocationSessionIdentity(stableDeviceID: "device", transport: .wifi,
                                              endpointClass: .direct, generation: 1)
        XCTAssertTrue(LocationReapplyAvailability.isOffered(connection: .failed("lost"), application: .idle))
        XCTAssertTrue(LocationReapplyAvailability.isOffered(
            connection: .ready(identity: session), application: .uncertain(lastReceipt: nil, reason: "loss")))
        XCTAssertTrue(LocationReapplyAvailability.isOffered(connection: .unavailable, application: .lost("loss")))
        XCTAssertFalse(LocationReapplyAvailability.isOffered(connection: .ready(identity: session), application: .idle))
        XCTAssertFalse(LocationReapplyAvailability.isOffered(connection: .unavailable, application: .clearing))
        XCTAssertFalse(LocationReapplyAvailability.isOffered(
            connection: .reconnecting(previousGeneration: 1, attempt: 1), application: .idle),
            "an automatic recovery burst reapplies by itself")
    }
}

// MARK: - P0-1 connection label reads the measured transport

@MainActor
final class MeasuredTransportPresentationTests: XCTestCase {
    private let coordinate = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
    private let session = LocationSessionIdentity(stableDeviceID: "udid", transport: .wifi, endpointClass: .remoteServiceDiscovery, generation: 7)

    private func state(measured: MeasuredTransport, generation: UInt64 = 7) -> LocationSessionState {
        let receipt = LocationInjectionReceipt(
            requestID: UUID(), session: UUID(), coordinate: coordinate, transport: .wifi,
            measuredTransport: measured, endpointClass: .remoteServiceDiscovery,
            sessionGeneration: generation, completedAt: Date(timeIntervalSince1970: 1), outcome: .applied
        )
        return LocationSessionState(desiredLocation: coordinate, lastAcknowledgedReceipt: receipt,
                                    connection: .ready(identity: session), application: .active(receipt: receipt))
    }

    func testLabelShowsMeasuredUSBEvenWhenWiFiWasRequested() {
        let p = LocationStatusPresentation(state: state(measured: .usb), deviceVisible: true)
        XCTAssertEqual(p.connectionLabel, "Ready over USB")
        XCTAssertTrue(p.sessionDiagnostic.contains("Wi-Fi requested, measured USB"), p.sessionDiagnostic)
    }

    func testLabelShowsMeasuredNetworkAsWiFi() {
        XCTAssertEqual(LocationStatusPresentation(state: state(measured: .network), deviceVisible: true).connectionLabel,
                       "Ready over Wi-Fi")
    }

    func testUnknownMeasurementIsShownHonestly() {
        let p = LocationStatusPresentation(state: state(measured: .unknown), deviceVisible: true)
        XCTAssertEqual(p.connectionLabel, "Ready · transport unknown")
        XCTAssertTrue(p.sessionDiagnostic.contains("measured unknown"), p.sessionDiagnostic)
    }

    func testStaleReceiptMeasurementDoesNotLabelTheNewSession() {
        let p = LocationStatusPresentation(state: state(measured: .network, generation: 6), deviceVisible: true)
        XCTAssertEqual(p.connectionLabel, "Ready · transport unknown")
        XCTAssertEqual(p.connectionReadyTransport, .unknown, "a stale receipt proves no transport (UX-3b glyph)")
    }

    /// UX-3b (owner decision 2026-12-07): the compact glyph follows the measured transport only.
    func testTheReadyTransportIsTheMeasuredOne() {
        XCTAssertEqual(LocationStatusPresentation(state: state(measured: .usb), deviceVisible: true).connectionReadyTransport, .usb)
        XCTAssertEqual(LocationStatusPresentation(state: state(measured: .network), deviceVisible: true).connectionReadyTransport, .network)
        XCTAssertEqual(LocationStatusPresentation(state: state(measured: .unknown), deviceVisible: true).connectionReadyTransport, .unknown)
        XCTAssertNil(LocationStatusPresentation(state: LocationSessionState(), deviceVisible: true).connectionReadyTransport,
                     "no transport without a Ready connection")
    }
}

// MARK: - UX-3b row text and plan (moved from UIComponentTests.swift so that file stays under its size limit)

/// UX-3b owner option 2 (2026-12-05): the Applied cell's short value, tooltip and VoiceOver value.
@MainActor
final class AppliedLocationTextTests: XCTestCase {
    private let point = LocationCoordinate(latitude: -33.868820, longitude: -151.209296)

    func testWithoutACoordinateTheCellReadsNoneAsBefore() {
        let text = AppliedLocationText(coordinate: nil, placeName: "Somewhere")
        XCTAssertEqual(text.value, LocationStatusStrip.noCoordinate)
        XCTAssertEqual(text.accessibilityValue, LocationStatusStrip.noCoordinate)
        XCTAssertFalse(text.help.contains("Somewhere"), "a name never shows without an acknowledged coordinate")
    }

    func testAKnownPlaceNameIsTheValueAndTheCoordinateIsInTheTooltipAndVoiceOver() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let text = AppliedLocationText(coordinate: point, placeName: "  Circular Quay, Sydney ")
        XCTAssertEqual(text.value, "Circular Quay, Sydney")
        XCTAssertEqual(text.help, "Applied: Circular Quay, Sydney, -33.868820, -151.209296")
        XCTAssertEqual(text.accessibilityValue, "Circular Quay, Sydney, -33.868820, -151.209296")
    }

    func testWithoutANameTheValueIsAppliedAndTheCoordinateStaysInTheTooltipAndVoiceOver() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        for name in [nil, "", "   "] as [String?] {
            let text = AppliedLocationText(coordinate: point, placeName: name)
            XCTAssertEqual(text.value, "Applied", "name \(String(describing: name))")
            XCTAssertEqual(text.help, "Applied: -33.868820, -151.209296")
            XCTAssertEqual(text.accessibilityValue, "-33.868820, -151.209296")
        }
    }

    func testTheLastAppliedStepReadsAppliedAndKeepsTheNameInTheTooltipAndVoiceOver() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        let text = AppliedLocationText(coordinate: point, placeName: "Circular Quay, Sydney", showsName: false)
        XCTAssertEqual(text.value, "Applied")
        XCTAssertEqual(text.help, "Applied: Circular Quay, Sydney, -33.868820, -151.209296")
        XCTAssertEqual(text.accessibilityValue, "Circular Quay, Sydney, -33.868820, -151.209296")
        XCTAssertEqual(AppliedLocationText(coordinate: nil, placeName: "x", showsName: false).value, LocationStatusStrip.noCoordinate)
    }

    func testTheFooterAndTheCellUseTheSameFullCoordinate() throws {
        XCTAssertEqual(AppliedLocationText.coordinate(point), "-33.868820, -151.209296")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let map = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/SimulationView.swift"), encoding: .utf8)
        let content = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(map.contains("Text(AppliedLocationText.coordinate(location))"), "the map footer shows the full coordinate")
        XCTAssertTrue(content.contains("help: applied.help, accessibilityValue: applied.accessibilityValue"),
                      "the Applied cell carries the coordinate in its tooltip and VoiceOver value")
        let strip = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/DesignSystem.swift"), encoding: .utf8)
        XCTAssertTrue(strip.contains(".help(cell.help ?? title)"), "LocationStatusStrip shows each cell's tooltip")
        XCTAssertFalse(content.contains("status.appliedCoordinateLabel"), "the row no longer shows the coordinate itself")
    }
}

/// Owner decision (2026-12-06): focus from a click or a key only, never by itself at launch.
/// AUDIT-18 item 1: Location › Set Location… (⌘L) expands and focuses search, never behind Settings.
final class SearchFocusPolicyTests: XCTestCase {
    func testOnlyAUserEventGivesTheSearchFieldFocus() {
        for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .keyDown] {
            XCTAssertTrue(SearchFocusPolicy.acceptsFocus(during: event), "\(event.rawValue)")
        }
        for event in [nil, NSEvent.EventType.appKitDefined, .systemDefined, .applicationDefined, .mouseMoved] as [NSEvent.EventType?] {
            XCTAssertFalse(SearchFocusPolicy.acceptsFocus(during: event), String(describing: event?.rawValue))
        }
    }

    func testFocusRequestExpandsAndFocusesSearchWhenAllowedAndIgnoresBehindSettings() {
        let wide = SearchFocusPolicy.resolveFocusRequest(
            showSettings: false, isSettingsPanelShown: false, isSearchCollapsed: false, isSearchExpanded: false
        )
        XCTAssertEqual(wide, .init(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: true))

        let collapsed = SearchFocusPolicy.resolveFocusRequest(
            showSettings: false, isSettingsPanelShown: false, isSearchCollapsed: true, isSearchExpanded: false
        )
        XCTAssertEqual(
            collapsed,
            .init(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: false),
            "collapsed search defers @FocusState assignment to .onAppear so SwiftUI does not collapse it mid-mount"
        )

        let alreadyExpanded = SearchFocusPolicy.resolveFocusRequest(
            showSettings: false, isSettingsPanelShown: false, isSearchCollapsed: true, isSearchExpanded: true
        )
        XCTAssertEqual(alreadyExpanded, .init(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: true))

        for (showSettings, panelShown) in [(true, false), (false, true), (true, true)] {
            for collapsedFlag in [false, true] {
                for expandedFlag in [false, true] {
                    XCTAssertEqual(
                        SearchFocusPolicy.resolveFocusRequest(
                            showSettings: showSettings,
                            isSettingsPanelShown: panelShown,
                            isSearchCollapsed: collapsedFlag,
                            isSearchExpanded: expandedFlag
                        ),
                        .ignored,
                        "⌘L focus request must never act while Settings is open"
                    )
                }
            }
        }
    }

    func testFocusChangeAndLayoutTransitionPoliciesPreservePendingFocus() {
        let grantedByRequest = SearchFocusPolicy.resolveFocusChange(focused: true, wasRequested: true, currentEvent: nil)
        XCTAssertEqual(grantedByRequest, .init(shouldClearPendingRequest: true, shouldRejectFocus: false, shouldCollapseSearch: false))

        let rejectedAtLaunch = SearchFocusPolicy.resolveFocusChange(focused: true, wasRequested: false, currentEvent: nil)
        XCTAssertEqual(rejectedAtLaunch, .init(shouldClearPendingRequest: true, shouldRejectFocus: true, shouldCollapseSearch: false))

        let grantedByClick = SearchFocusPolicy.resolveFocusChange(focused: true, wasRequested: false, currentEvent: .leftMouseDown)
        XCTAssertEqual(grantedByClick, .init(shouldClearPendingRequest: true, shouldRejectFocus: false, shouldCollapseSearch: false))

        let blurWhilePending = SearchFocusPolicy.resolveFocusChange(focused: false, wasRequested: true, currentEvent: nil)
        XCTAssertEqual(blurWhilePending, .init(shouldClearPendingRequest: false, shouldRejectFocus: false, shouldCollapseSearch: false),
                       "transient focus loss during view swap must keep a pending focus request alive and avoid collapsing search")

        let blurAfterFocus = SearchFocusPolicy.resolveFocusChange(focused: false, wasRequested: false, currentEvent: nil)
        XCTAssertEqual(blurAfterFocus, .init(shouldClearPendingRequest: false, shouldRejectFocus: false, shouldCollapseSearch: true))

        XCTAssertEqual(
            SearchFocusPolicy.resolveLayoutTransition(
                isSearchCollapsed: true, isSearchExpanded: false, isSearchFocused: true,
                searchFocusRequested: false, isSettingsOpen: false
            ),
            .init(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: false),
            "collapsing the row while search is focused must expand the overlay and keep focus pending"
        )
        XCTAssertEqual(
            SearchFocusPolicy.resolveLayoutTransition(
                isSearchCollapsed: false, isSearchExpanded: true, isSearchFocused: false,
                searchFocusRequested: true, isSettingsOpen: false
            ),
            .init(shouldExpand: false, shouldRequestFocus: true, shouldFocusImmediately: true),
            "widening the row while a focus request is pending must re-apply focus to the inline field"
        )
        XCTAssertEqual(
            SearchFocusPolicy.resolveLayoutTransition(
                isSearchCollapsed: true, isSearchExpanded: false, isSearchFocused: false,
                searchFocusRequested: false, isSettingsOpen: false
            ),
            .ignored,
            "layout transitions with no active or pending focus must never expand or focus search"
        )
        XCTAssertEqual(
            SearchFocusPolicy.resolveLayoutTransition(
                isSearchCollapsed: true, isSearchExpanded: false, isSearchFocused: true,
                searchFocusRequested: true, isSettingsOpen: true
            ),
            .ignored,
            "layout transitions must never act while Settings is open"
        )
        XCTAssertEqual(SearchFocusPolicy.resolveDeferredFocusAttempt(showSettings: false, isSettingsPanelShown: false, isSearchFocused: false),
                       .init(shouldFocus: true, shouldClearPendingRequest: false, shouldCollapseSearch: false))
        XCTAssertEqual(SearchFocusPolicy.resolveDeferredFocusAttempt(showSettings: false, isSettingsPanelShown: false, isSearchFocused: true),
                       .init(shouldFocus: false, shouldClearPendingRequest: true, shouldCollapseSearch: false),
                       "repeated ⌘L while already focused must clear searchFocusRequested so a subsequent blur collapses search")
        XCTAssertEqual(SearchFocusPolicy.resolveDeferredFocusAttempt(showSettings: true, isSettingsPanelShown: false, isSearchFocused: false),
                       .init(shouldFocus: false, shouldClearPendingRequest: true, shouldCollapseSearch: true),
                       "abandoned deferred focus behind Settings must clear searchFocusRequested and collapse search")
    }

    @MainActor
    private func makeHostedContentView(
        state: AppState,
        initialState: ContentViewInitialState,
        size: CGSize
    ) -> (NSWindow, NSHostingView<AnyView>) {
        let window = TestAppWindow.make(size: size)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(
            rootView: AnyView(
                ContentView(initialState: initialState)
                    .environmentObject(state)
                    .environmentObject(TunneldManager.shared)
                    .defaultAppStorage(AppPreferences.store)
            )
        )
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        return (window, host)
    }

    @MainActor
    private func tearDownHostedWindow(_ window: NSWindow) {
        window.orderOut(nil)
        window.close()
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    @MainActor
    func testContentViewReactsToLocationSearchFocusRequestAndExpandsCollapsedSearch() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Mounts ContentView in a titled TestAppWindow.")

        // Mounted ContentView at minimum width (800x600): search starts collapsed (36 pt),
        // and calling requestLocationSearchFocus() expands AND focuses the search field.
        let openState = AppState(startBackgroundServices: false)
        let size = WindowLayout.minimumContentSize
        let (openWindow, openHost) = makeHostedContentView(
            state: openState,
            initialState: ContentViewInitialState(mode: .teleport),
            size: size
        )
        defer { tearDownHostedWindow(openWindow) }

        MapOverlayFrames.frames = [:]
        MapOverlayFrames.settled = [:]
        MapOverlayFrames.locationRow = nil
        await TestAppWindow.settle(openWindow, openHost, size: size) {
            MapOverlayFrames.locationRow?.plan.searchCollapsed == true
                && MapOverlayFrames.settled["locationBar.search"] != nil
        }
        let initialWidth = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width)
        XCTAssertEqual(initialWidth, LocationPanelMetrics.collapsedSearchWidth, accuracy: 1.0,
                       "search starts collapsed at minimum window width")
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, false,
                       "search must not take focus at launch")

        openState.requestLocationSearchFocus()
        await TestAppWindow.settle(openWindow, openHost, size: size) {
            (MapOverlayFrames.settled["locationBar.search"]?.width ?? 0) > LocationPanelMetrics.collapsedSearchWidth + 100
                && MapOverlayFrames.locationRow?.searchFocused == true
        }
        let expandedWidth = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width)
        XCTAssertGreaterThan(expandedWidth, LocationPanelMetrics.collapsedSearchWidth + 100,
                             "requestLocationSearchFocus() must expand collapsed search in mounted ContentView")
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, true,
                       "requestLocationSearchFocus() must focus the expanded search field in mounted ContentView")

        // PR #25 review (cubic 4983789076): invoking ⌘L again while already focused must not leave
        // searchFocusRequested stuck true and block a subsequent real blur from collapsing search.
        openState.requestLocationSearchFocus()
        await TestAppWindow.settle(openWindow, openHost, size: size)
        openWindow.makeFirstResponder(nil)
        await TestAppWindow.settle(openWindow, openHost, size: size) {
            MapOverlayFrames.locationRow?.searchFocused == false
                && abs((MapOverlayFrames.settled["locationBar.search"]?.width ?? 0) - LocationPanelMetrics.collapsedSearchWidth) <= 1.0
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, false,
                       "blurring the search field must clear searchFocused")
        let widthAfterBlur = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width)
        XCTAssertEqual(widthAfterBlur, LocationPanelMetrics.collapsedSearchWidth, accuracy: 1.0,
                       "real blur after repeated ⌘L must collapse search rather than leaving it stuck open")
    }

    @MainActor
    func testContentViewPreservesExpandedFocusedSearchAcrossRowCollapseAndExpandResizes() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Mounts ContentView in a titled TestAppWindow.")

        // Fire ⌘L while the row is wide (searchCollapsed == false, so focus is granted immediately),
        // then narrow the window so the row collapses (searchCollapsed flips false -> true),
        // then widen back (true -> false). Search must remain focused across both layout transitions.
        let state = AppState(startBackgroundServices: false)
        let wideSize = CGSize(width: 1400, height: 700)
        let narrowSize = WindowLayout.minimumContentSize
        let (window, host) = makeHostedContentView(
            state: state,
            initialState: ContentViewInitialState(mode: .teleport),
            size: wideSize
        )
        defer { tearDownHostedWindow(window) }

        MapOverlayFrames.frames = [:]
        MapOverlayFrames.settled = [:]
        MapOverlayFrames.locationRow = nil
        await TestAppWindow.settle(window, host, size: wideSize) {
            MapOverlayFrames.locationRow?.plan.searchCollapsed == false
                && MapOverlayFrames.settled["locationBar.search"] != nil
        }
        state.requestLocationSearchFocus()
        await TestAppWindow.settle(window, host, size: wideSize) {
            MapOverlayFrames.locationRow?.searchFocused == true
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, true,
                       "⌘L at wide width must focus the inline search field")

        // Narrow the window to minimum width so locationRowPlan.searchCollapsed flips false -> true.
        MapOverlayFrames.settled = [:]
        await TestAppWindow.settle(window, host, size: narrowSize) {
            MapOverlayFrames.locationRow?.plan.searchCollapsed == true
                && (MapOverlayFrames.settled["locationBar.search"]?.width ?? 0) > LocationPanelMetrics.collapsedSearchWidth + 100
                && MapOverlayFrames.locationRow?.searchFocused == true
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.plan.searchCollapsed, true,
                       "narrowing to minimum width must flip locationRowPlan.searchCollapsed to true")
        let expandedWidth = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width)
        XCTAssertGreaterThan(expandedWidth, LocationPanelMetrics.collapsedSearchWidth + 100,
                             "narrowing the window while search is focused via ⌘L must keep search expanded")
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, true,
                       "narrowing the window while search is focused via ⌘L must preserve search focus")

        // Widen back to wideSize so locationRowPlan.searchCollapsed flips true -> false.
        await TestAppWindow.settle(window, host, size: wideSize) {
            MapOverlayFrames.locationRow?.plan.searchCollapsed == false
                && MapOverlayFrames.locationRow?.searchFocused == true
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.plan.searchCollapsed, false,
                       "widening back to 1400x700 must flip locationRowPlan.searchCollapsed to false")
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, true,
                       "widening the window while search is focused must preserve focus on the inline search field")
    }

    @MainActor
    func testContentViewIgnoresLocationSearchFocusRequestWhileSettingsIsOpen() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Mounts ContentView in a titled TestAppWindow.")

        // Separate window & test method so no other mounted window can overwrite MapOverlayFrames.
        let settingsState = AppState(startBackgroundServices: false)
        let size = WindowLayout.minimumContentSize
        let (settingsWindow, settingsHost) = makeHostedContentView(
            state: settingsState,
            initialState: ContentViewInitialState(mode: .teleport, showSettings: true),
            size: size
        )
        defer { tearDownHostedWindow(settingsWindow) }

        MapOverlayFrames.frames = [:]
        MapOverlayFrames.settled = [:]
        MapOverlayFrames.locationRow = nil
        await TestAppWindow.settle(settingsWindow, settingsHost, size: size) {
            settingsState.isSettingsPanelShown
                && MapOverlayFrames.locationRow?.plan.searchCollapsed == true
                && MapOverlayFrames.settled["locationBar.search"] != nil
        }

        // First verify AppState's own shortcut guard blocks increment while Settings is open.
        settingsState.requestLocationSearchFocus()
        XCTAssertEqual(settingsState.locationSearchFocusRequest, 0,
                       "AppState.requestLocationSearchFocus() must ignore requests while isSettingsPanelShown is true")

        // Next drive a real locationSearchFocusRequest change (0 -> 1) in one synchronous turn
        // while ContentView's showSettings stays true, exercising ContentView's own Settings guard.
        settingsState.isSettingsPanelShown = false
        settingsState.requestLocationSearchFocus()
        settingsState.isSettingsPanelShown = true
        XCTAssertEqual(settingsState.locationSearchFocusRequest, 1,
                       "test setup must increment locationSearchFocusRequest so ContentView's .onChange handler runs")
        await TestAppWindow.settle(settingsWindow, settingsHost, size: size)
        XCTAssertTrue(settingsState.isSettingsPanelShown, "Settings panel must remain shown")
        let widthBehindSettings = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width)
        XCTAssertEqual(widthBehindSettings, LocationPanelMetrics.collapsedSearchWidth, accuracy: 1.0,
                       "search must stay collapsed when locationSearchFocusRequest fires behind Settings")
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, false,
                       "search must never take focus behind Settings")
    }

    func testContentViewFocusHandlerWiringCoversDirectDeferredAndLayoutTransitions() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let content = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        let onChangeStart = try XCTUnwrap(content.range(of: ".onChange(of: appState.locationSearchFocusRequest)"))
        let onChangeEnd = try XCTUnwrap(content.range(of: ".collectsMapOverlayFrames()", range: onChangeStart.upperBound..<content.endIndex))
        let onChangeSlice = String(content[onChangeStart.lowerBound..<onChangeEnd.lowerBound])
        XCTAssertTrue(onChangeSlice.contains("SearchFocusPolicy.resolveFocusRequest("),
                      "ContentView must route locationSearchFocusRequest through SearchFocusPolicy.resolveFocusRequest")
        XCTAssertTrue(onChangeSlice.contains(".onChange(of: locationRowPlan.searchCollapsed)"),
                      "ContentView must re-evaluate search focus when locationRowPlan.searchCollapsed changes")
        XCTAssertTrue(onChangeSlice.contains("SearchFocusPolicy.resolveLayoutTransition("),
                      "ContentView layout-change handler must route through SearchFocusPolicy.resolveLayoutTransition")
        let onAppearFocus = try XCTUnwrap(content.range(of: "if expanded {"))
        let onAppearEnd = try XCTUnwrap(content.range(of: ".frame(maxWidth: .infinity)", range: onAppearFocus.upperBound..<content.endIndex))
        let onAppearSlice = String(content[onAppearFocus.lowerBound..<onAppearEnd.lowerBound])
        XCTAssertTrue(onAppearSlice.contains("deliverDeferredSearchFocus()"),
                      "deferred .onAppear focus on expanded searchBarPanel must route through deliverDeferredSearchFocus()")
        XCTAssertTrue(content.contains("SearchFocusPolicy.resolveDeferredFocusAttempt("),
                      "deliverDeferredSearchFocus() must route through SearchFocusPolicy.resolveDeferredFocusAttempt")
        XCTAssertTrue(content.contains("SearchFocusPolicy.resolveFocusChange("),
                      "ContentView.onChange(of: searchFocused) must route through SearchFocusPolicy.resolveFocusChange")
    }
}

/// UX-3b owner decision (2026-12-07): the compact Connection cell shows only what the receipt measured.
final class ConnectionCellTextTests: XCTestCase {
    func testEachMeasuredTransportHasItsOwnGlyphAndTheFullTextStaysInTheTooltipAndVoiceOver() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Compares the app's localized strings, which only the app bundle carries.")
        for (transport, label, glyph) in [(MeasuredTransport.usb, "Ready over USB", "cable.connector"),
                                          (.network, "Ready over Wi-Fi", "wifi"),
                                          (.unknown, "Ready · transport unknown", "questionmark.circle")] {
            let compact = ConnectionCellText(label: label, readyTransport: transport, compact: true)
            XCTAssertEqual(compact.value, "Ready", label)
            XCTAssertEqual(compact.glyph, glyph, label)
            XCTAssertEqual(compact.help, "Connection: \(label)")
            XCTAssertEqual(compact.accessibilityValue, label)
        }
    }

    func testTheUnknownTransportNeverShowsAUSBOrWiFiGlyph() {
        let unknown = ConnectionCellText(label: "Ready · transport unknown", readyTransport: .unknown, compact: true)
        XCTAssertNotEqual(unknown.glyph, ConnectionCellText.glyph(for: .usb))
        XCTAssertNotEqual(unknown.glyph, ConnectionCellText.glyph(for: .network))
    }

    func testTheFullTextReturnsWhenThereIsRoomAndForEveryConnectionThatIsNotAConfirmedReady() {
        let wide = ConnectionCellText(label: "Ready over Wi-Fi", readyTransport: .network, compact: false)
        XCTAssertEqual(wide.value, "Ready over Wi-Fi")
        XCTAssertNil(wide.glyph)
        for label in ["Not confirmed", "Reconnecting", "Lost", "Unavailable"] {
            let text = ConnectionCellText(label: label, readyTransport: nil, compact: true)
            XCTAssertEqual(text.value, label)
            XCTAssertNil(text.glyph, label)
            XCTAssertEqual(text.accessibilityValue, label)
        }
    }
}

/// UX-3b: the pure compaction plan (a) titles, (b) icon actions, (e) Applied without its name,
/// (f) compact Connection, (c) search width, and last (d) icon-only modes.
final class LocationRowPlanTests: XCTestCase {
    private let widths = LocationRowPlan.Widths(modesLabelled: 440, modesIconOnly: 240, status: [520, 400, 330, 300, 260])

    private func plan(_ row: CGFloat, focused: Bool = false) -> LocationRowPlan {
        LocationRowPlan.make(rowWidth: row, widths: widths, searchFocused: focused)
    }

    func testAWideRowIsNotCompacted() {
        let wide = plan(1800 - 32)
        XCTAssertEqual(wide.status, .titled)
        XCTAssertFalse(wide.modesIconOnly)
        XCTAssertEqual(wide.searchWidth, min(LocationPanelMetrics.searchMaxWidth,
                                             LocationPanelMetrics.searchBaseWidth + (1800 - 32 - LocationPanelMetrics.referenceRowWidth) / 4))
    }

    /// Compaction walks every `LocationRowPlan.steps` entry in exact order with exact fit
    /// boundaries and zero overlap at every row width.
    func testCompactionProgressesMonotonicallyWithNoOverlap() {
        let narrow = LocationRowPlan.Widths(modesLabelled: 440, modesIconOnly: 240, status: [520, 400, 330, 300, 200])
        func stepKey(_ candidate: LocationRowPlan) -> String {
            "\(candidate.status.rawValue):\(candidate.modesIconOnly):\(candidate.searchCollapsed)"
        }
        let expectedOrder = ["0:false:false", "1:false:false", "2:false:false", "3:false:false", "4:false:false",
                             "2:true:false", "3:true:false", "4:true:false", "4:true:true"]
        var visited: [String] = []
        for row in stride(from: CGFloat(1800), through: 520, by: -10) {
            let result = LocationRowPlan.make(rowWidth: row, widths: narrow, searchFocused: false)
            let key = stepKey(result)
            if visited.last != key { visited.append(key) }
            let modesW = result.modesIconOnly ? narrow.modesIconOnly : narrow.modesLabelled
            let modesMinX = (row - modesW) / 2 + result.modesOffset
            XCTAssertGreaterThanOrEqual(modesMinX - result.searchWidth, LocationPanelMetrics.sectionGap - 0.5, "row \(row)")
            XCTAssertGreaterThanOrEqual((row - narrow.width(of: result.status)) - (modesMinX + modesW),
                                        LocationPanelMetrics.sectionGap - 0.5, "row \(row)")
        }
        XCTAssertEqual(visited, expectedOrder, "compaction must visit every LocationRowPlan.steps form in exact order")
        // Exact fit boundaries: searchMin(240) + modes + status + 2*gap(20) for each transition.
        for (idx, fitRow) in [CGFloat(1220), 1100, 1030, 1000, 900, 830, 800, 700].enumerated() {
            XCTAssertEqual(stepKey(LocationRowPlan.make(rowWidth: fitRow, widths: narrow, searchFocused: false)), expectedOrder[idx], "fit \(fitRow)")
            XCTAssertEqual(stepKey(LocationRowPlan.make(rowWidth: fitRow - 1, widths: narrow, searchFocused: false)), expectedOrder[idx + 1], "below \(fitRow)")
        }
    }

    func testSearchNeverExceedsItsSideAndNeverMovesModeBarOnFocus() {
        for widthsCase in [widths, measured] {
            for row in stride(from: CGFloat(768), through: 2400, by: 24) {
                let unfocused = LocationRowPlan.make(rowWidth: row, widths: widthsCase, searchFocused: false)
                let focused = LocationRowPlan.make(rowWidth: row, widths: widthsCase, searchFocused: true)
                XCTAssertEqual(focused.modesOffset, unfocused.modesOffset, accuracy: 0.001, "row \(row)")
                XCTAssertLessThanOrEqual(unfocused.searchWidth, unfocused.side + 0.001, "row \(row)")
                XCTAssertLessThanOrEqual(unfocused.searchWidth, LocationPanelMetrics.searchMaxWidth, "row \(row)")
                if !unfocused.searchCollapsed { XCTAssertEqual(focused.searchWidth, unfocused.side, accuracy: 0.001, "row \(row)") }
            }
        }
    }

    /// The widths measured on this Mac (modes 460 labelled / 240 icon-only; status forms 649 to 419.5).
    private let measured = LocationRowPlan.Widths(modesLabelled: 460, modesIconOnly: 240, status: [649, 631.5, 587.5, 519.5, 419.5])

    func testTheMinimumWindowIsOneRowWithBalancedModeSpacing() {
        let rowWidth = WindowLayout.minimumContentSize.width - 32
        let minimum = LocationRowPlan.make(rowWidth: rowWidth, widths: measured, searchFocused: false)
        XCTAssertEqual(minimum.status, .connectionCompact)
        XCTAssertTrue(minimum.modesIconOnly)
        XCTAssertTrue(minimum.searchCollapsed)
        XCTAssertEqual(minimum.searchWidth, LocationPanelMetrics.collapsedSearchWidth)
        let modesMinX = (rowWidth - measured.modesIconOnly) / 2 + minimum.modesOffset
        XCTAssertEqual(modesMinX - minimum.searchWidth, (rowWidth - measured.status[4]) - (modesMinX + measured.modesIconOnly), accuracy: 0.5)
    }

    func testMacBookWidthsKeepLabelledModesInsteadOfWastingLeadingSlack() {
        for windowWidth in [WindowLayout.oneRowDesignSize.width, CGFloat(1280)] {
            let rowWidth = windowWidth - 32
            let result = LocationRowPlan.make(rowWidth: rowWidth, widths: measured, searchFocused: false)
            XCTAssertFalse(result.modesIconOnly, "\(Int(windowWidth)) pt window keeps labelled 5 modes")
            XCTAssertFalse(result.searchCollapsed, "\(Int(windowWidth)) pt window keeps expanded search")
            XCTAssertGreaterThanOrEqual(result.searchWidth, LocationPanelMetrics.searchMinWidth)
        }
        // Wide windows with normal status keep the 5 modes dead-center.
        let standardWide = LocationRowPlan.Widths(modesLabelled: 460, modesIconOnly: 240, status: [520, 460, 420, 380, 340])
        for window in [CGFloat(1728), CGFloat(1800)] {
            XCTAssertEqual(LocationRowPlan.make(rowWidth: window - 32, widths: standardWide, searchFocused: false).modesOffset, 0, "\(window)")
        }
        let medium = LocationRowPlan.make(rowWidth: 928, widths: measured, searchFocused: false)
        XCTAssertFalse(medium.searchCollapsed)
        XCTAssertTrue(medium.modesIconOnly)
    }

    /// Escape or losing focus closes the opened search field and keeps what was typed (WIN-2 step 5).
    func testClosingTheCollapsedSearchKeepsTheTypedText() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"))
        let collapse = try XCTUnwrap(source.range(of: "private func collapseSearch() {").map { source[$0.lowerBound...].prefix { $0 != "\n" } })
        XCTAssertEqual(String(collapse), "private func collapseSearch() { searchExpanded = false }")
        XCTAssertTrue(source.contains(".onExitCommand { collapseSearch() }"), "Escape closes it")
        XCTAssertTrue(source.contains("if change.shouldCollapseSearch { collapseSearch() }")
                      && SearchFocusPolicy.resolveFocusChange(focused: false, wasRequested: false, currentEvent: nil).shouldCollapseSearch,
                      "losing focus closes it")
        XCTAssertFalse(source.contains("searchText = \"\""), "nothing in the window clears the typed text")
    }

    func testAnUnmeasuredRowIsNotCompacted() {
        let unmeasured = LocationRowPlan.make(rowWidth: 0, widths: widths, searchFocused: false)
        XCTAssertEqual(unmeasured.status, .titled)
        XCTAssertFalse(unmeasured.modesIconOnly)
        XCTAssertEqual(unmeasured.searchWidth, LocationPanelMetrics.searchBaseWidth)
    }

    /// AUDIT-18 item 2: Reapply and Clear become icon-only at `.iconActions` and must stay
    /// icon-only in every narrower form (`.appliedShort`, `.connectionCompact`) instead of
    /// reverting to full text buttons when width is scarcest.
    func testCompactStatusFormsKeepIconOnlyActions() throws {
        XCTAssertFalse(LocationRowPlan.StatusForm.titled.usesIconActions)
        XCTAssertFalse(LocationRowPlan.StatusForm.valuesOnly.usesIconActions)
        XCTAssertTrue(LocationRowPlan.StatusForm.iconActions.usesIconActions)
        XCTAssertTrue(LocationRowPlan.StatusForm.appliedShort.usesIconActions)
        XCTAssertTrue(LocationRowPlan.StatusForm.connectionCompact.usesIconActions)

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let content = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(content.range(of: "private func statusBarPanel("))
        let end = try XCTUnwrap(content.range(of: "private var searchField: some View", range: start.upperBound..<content.endIndex))
        let body = String(content[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("let iconActions = form.usesIconActions"),
                      "statusBarPanel must derive iconActions from form.usesIconActions")
        XCTAssertTrue(body.contains("reapplyLocationButton(iconOnly: iconActions)"),
                      "statusBarPanel must pass iconActions to reapplyLocationButton")
        XCTAssertTrue(body.contains("clearLocationButton(iconOnly: iconActions)"),
                      "statusBarPanel must pass iconActions to clearLocationButton")
        XCTAssertFalse(body.contains("form == .iconActions"),
                       "statusBarPanel must not revert narrower forms to full text buttons")
    }
}
