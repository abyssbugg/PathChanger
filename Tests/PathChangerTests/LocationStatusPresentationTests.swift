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

    func testAKnownPlaceNameIsTheValueAndTheCoordinateIsInTheTooltipAndVoiceOver() {
        let text = AppliedLocationText(coordinate: point, placeName: "  Circular Quay, Sydney ")
        XCTAssertEqual(text.value, "Circular Quay, Sydney")
        XCTAssertEqual(text.help, "Applied: Circular Quay, Sydney, -33.868820, -151.209296")
        XCTAssertEqual(text.accessibilityValue, "Circular Quay, Sydney, -33.868820, -151.209296")
    }

    func testWithoutANameTheValueIsAppliedAndTheCoordinateStaysInTheTooltipAndVoiceOver() {
        for name in [nil, "", "   "] as [String?] {
            let text = AppliedLocationText(coordinate: point, placeName: name)
            XCTAssertEqual(text.value, "Applied", "name \(String(describing: name))")
            XCTAssertEqual(text.help, "Applied: -33.868820, -151.209296")
            XCTAssertEqual(text.accessibilityValue, "-33.868820, -151.209296")
        }
    }

    func testTheLastAppliedStepReadsAppliedAndKeepsTheNameInTheTooltipAndVoiceOver() {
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
final class SearchFocusPolicyTests: XCTestCase {
    func testOnlyAUserEventGivesTheSearchFieldFocus() {
        for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .keyDown] {
            XCTAssertTrue(SearchFocusPolicy.acceptsFocus(during: event), "\(event.rawValue)")
        }
        for event in [nil, NSEvent.EventType.appKitDefined, .systemDefined, .applicationDefined, .mouseMoved] as [NSEvent.EventType?] {
            XCTAssertFalse(SearchFocusPolicy.acceptsFocus(during: event), String(describing: event?.rawValue))
        }
    }
}

/// UX-3b owner decision (2026-12-07): the compact Connection cell shows only what the receipt measured.
final class ConnectionCellTextTests: XCTestCase {
    func testEachMeasuredTransportHasItsOwnGlyphAndTheFullTextStaysInTheTooltipAndVoiceOver() {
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

    /// The row width at which a side of the labelled modes is exactly `status` wide.
    private func row(fitting status: CGFloat, modes: CGFloat = 440) -> CGFloat { modes + 2 * (status + 10) }

    func testAWideRowIsNotCompacted() {
        let wide = plan(1800 - 32)
        XCTAssertEqual(wide.status, .titled)
        XCTAssertFalse(wide.modesIconOnly)
        XCTAssertEqual(wide.searchWidth, min(LocationPanelMetrics.searchMaxWidth,
                                             LocationPanelMetrics.searchBaseWidth + (1800 - 32 - LocationPanelMetrics.referenceRowWidth) / 4))
    }

    func testStepsEngageInOrderAsTheRowShrinks() {
        XCTAssertEqual(plan(row(fitting: 520)).status, .titled)
        XCTAssertEqual(plan(row(fitting: 520) - 2).status, .valuesOnly, "(a) first")
        XCTAssertEqual(plan(row(fitting: 400) - 2).status, .iconActions, "(b) next")
        XCTAssertEqual(plan(row(fitting: 330) - 2).status, .appliedShort, "(e) the Applied cell drops its name")
        XCTAssertEqual(plan(row(fitting: 300) - 2).status, .connectionCompact, "(f) only when status still does not fit")
        XCTAssertFalse(plan(row(fitting: 260)).modesIconOnly, "(d) not while the labelled modes leave room")
        let tight = plan(row(fitting: 260) - 2)
        XCTAssertTrue(tight.modesIconOnly, "(d) last, only where the most compact status no longer fits")
        XCTAssertEqual(tight.side, (row(fitting: 260) - 2 - 240) / 2 - 10)
        XCTAssertEqual(tight.status, .iconActions, "the room the icon-only modes free brings the name and the full text back")
    }

    func testSearchNeverExceedsItsSideAndTakesTheWholeSideWhileFocused() {
        for row in stride(from: CGFloat(900), through: 2400, by: 50) {
            let unfocused = plan(row)
            XCTAssertLessThanOrEqual(unfocused.searchWidth, unfocused.side, "row \(row)")
            XCTAssertLessThanOrEqual(unfocused.searchWidth, LocationPanelMetrics.searchMaxWidth, "row \(row)")
            XCTAssertEqual(plan(row, focused: true).searchWidth, unfocused.side, "row \(row)")
        }
    }

    /// WIN-1: the widths measured at 960 x 640 (modes 460 labelled / 240 icon-only; status forms 649 to 419.5).
    private let measured = LocationRowPlan.Widths(modesLabelled: 460, modesIconOnly: 240, status: [649, 631.5, 587.5, 519.5, 419.5])

    func testTheMinimumWindowPutsTheStatusOnASecondRow() {
        let narrow = LocationRowPlan.make(rowWidth: WindowLayout.minimumContentSize.width - 32, widths: measured, searchFocused: false)
        XCTAssertTrue(narrow.statusOnSecondRow, "a 928 pt row cannot hold search, modes and status side by side")
        XCTAssertTrue(narrow.modesIconOnly, "labelled modes would leave search 224 pt, under its 240 pt minimum")
        XCTAssertEqual(narrow.side, (928 - 240) / 2 - 10)
        XCTAssertEqual(narrow.searchWidth, LocationPanelMetrics.searchBaseWidth)
        XCTAssertEqual(narrow.status, .titled, "the whole second row holds the titled status")
        XCTAssertEqual(narrow.panelHeight, 2 * LocationPanelMetrics.height + LocationPanelMetrics.sectionGap)
        XCTAssertEqual(LocationRowPlan.make(rowWidth: 928, widths: measured, searchFocused: true).searchWidth, narrow.side)
    }

    func testTheSecondRowStartsExactlyWhereOneRowNoLongerFits() {
        let threshold = measured.modesIconOnly + 2 * (measured.status[4] + LocationPanelMetrics.sectionGap)
        XCTAssertFalse(LocationRowPlan.make(rowWidth: threshold, widths: measured, searchFocused: false).statusOnSecondRow)
        XCTAssertTrue(LocationRowPlan.make(rowWidth: threshold - 1, widths: measured, searchFocused: false).statusOnSecondRow)
        for window in [WindowLayout.oneRowDesignSize.width, 1440, 1728, 1800] {
            let wide = LocationRowPlan.make(rowWidth: window - 32, widths: measured, searchFocused: false)
            XCTAssertFalse(wide.statusOnSecondRow, "\(window): one row")
            XCTAssertEqual(wide.panelHeight, LocationPanelMetrics.height, "\(window)")
        }
    }

    func testTheCardsStartOneGapUnderAPanelOfEitherHeight() {
        XCTAssertEqual(ModeContextCard.placementInsets, ModeContextCard.placementInsets(panelHeight: LocationPanelMetrics.height))
        XCTAssertEqual(ModeContextCard.placementInsets(panelHeight: LocationPanelMetrics.twoRowHeight).top,
                       Organic.space4 + LocationPanelMetrics.twoRowHeight + Organic.space3)
    }

    func testAnUnmeasuredRowIsNotCompacted() {
        let unmeasured = LocationRowPlan.make(rowWidth: 0, widths: widths, searchFocused: false)
        XCTAssertEqual(unmeasured.status, .titled)
        XCTAssertFalse(unmeasured.modesIconOnly)
        XCTAssertEqual(unmeasured.searchWidth, LocationPanelMetrics.searchBaseWidth)
    }
}
