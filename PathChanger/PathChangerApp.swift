//
//  PathChangerApp.swift
//  PathChanger
//
//  capability-compatible iOS Location Injection macOS Application
//  Modern Pro UI with full backend integration
//

import SwiftUI
import Combine
import AppKit

struct LocationStatusPresentation: Equatable {
#if DEBUG
    /// Constructions so far, for the GUI load benchmark (`GUIUpdateLoadTests`).
    /// Written only on the main thread in practice (views and AppState build it).
    static var debugBuildCount = 0
#endif
    let connectionLabel: String
    var connectionReadyTransport: MeasuredTransport? // measured transport of a confirmed Ready only (P0-1; UX-3b glyph)
    let applicationLabel: String
    let movementLabel: String
    let desiredCoordinateLabel: String
    let appliedCoordinateLabel: String
    let deviceLifecycleLabel: String
    let sessionDiagnostic: String
    let isSpoofing: Bool
    let isMovementActive: Bool
    let isMovementPaused: Bool
    let desiredCoordinate: LocationCoordinate?
    let appliedCoordinate: LocationCoordinate?
    let canApply: Bool
    let canMove: Bool
    let canClear: Bool

    /// `isAwaitingAutomaticReconnect`: PathChanger is waiting for the lost phone to reapply
    /// its held location (PRODUCT_REQUIREMENTS 7.3). The connection then reads Reconnecting,
    /// not Lost, and Clear stays usable: it is how the user stops the wait.
    init(
        state: LocationSessionState,
        deviceVisible: Bool,
        hasUnresolvedClear: Bool = false,
        isAwaitingAutomaticReconnect: Bool = false,
        isAutomaticReconnectExhausted: Bool = false,
        connectionUnconfirmed: Bool = false
    ) {
#if DEBUG
        Self.debugBuildCount += 1
#endif
        let ready: LocationSessionIdentity? = { if case .ready(let value) = state.connection { return value }; return nil }()
        let active: LocationInjectionReceipt? = {
            switch state.application {
            case .active(let value):
                return value
            case .applying:
                // A movement step is in flight: the location that was active when it
                // began is still the one held on the device until the next receipt
                // replaces it. Showing Applying for every step flickered Location, the
                // Applied chip and the map pin up to five times a second (live
                // 2026-11-01). After a failure or loss nothing is held (the helper
                // closed the connection), and the first application still reads Applying.
                return state.heldWhileApplying
            case .idle, .uncertain, .lost, .clearing, .failed:
                return nil
            }
        }()
        let current: LocationInjectionReceipt? = active.flatMap { receipt -> LocationInjectionReceipt? in
            guard let ready, receipt.sessionGeneration == ready.generation,
                  receipt.transport == ready.transport, receipt.endpointClass == ready.endpointClass,
                  receipt.outcome == .applied else { return nil }
            return receipt
        }
        isSpoofing = current != nil
        isMovementActive = {
            if case .moving = state.movement { return true }
            if case .paused = state.movement { return true }
            return false
        }()
        isMovementPaused = { if case .paused = state.movement { return true }; return false }()
        desiredCoordinate = state.stagedPick ?? state.desiredLocation
        appliedCoordinate = current?.coordinate
        switch state.connection {
        case .unavailable:
            connectionLabel = Self.localizedStatus("location.status.connection.unavailable", comment: "Connection unavailable")
        case .ready:
            // The transport is what the helper MEASURED for the connection that
            // carried the current applied receipt (P0-1). The session's
            // `transport` is only the requested connection key, so without a
            // current receipt the transport is not proven and reads unknown.
            let measured = current?.measuredTransport ?? .unknown
            let transport = switch measured {
            case .usb: "usb"
            case .network: "wifi"
            case .unknown: "unknown"
            }
            let key = "location.status.connection.ready.\(transport)"
            // P0-5b: a provisional session is not a probe. While the helper cannot
            // confirm the connection it reads Not confirmed, never Ready; gating still
            // follows `ready`.
            connectionLabel = connectionUnconfirmed
                ? Self.localizedStatus("location.status.connection.unconfirmed", comment: "Connection not confirmed")
                : Self.localizedStatus(key, comment: "Connection ready")
            connectionReadyTransport = connectionUnconfirmed ? nil : measured
        case .reconnecting:
            connectionLabel = Self.localizedStatus("location.status.connection.reconnecting", comment: "Connection reconnecting")
        case .failed:
            connectionLabel = isAwaitingAutomaticReconnect
                ? Self.localizedStatus("location.status.connection.reconnecting", comment: "Connection reconnecting")
                : Self.localizedStatus("location.status.connection.failed", comment: "Connection failed")
        }
        switch state.application {
        case .idle:
            applicationLabel = Self.localizedStatus("location.status.application.idle", comment: "Application idle")
        case .applying:
            applicationLabel = isSpoofing
                ? Self.localizedStatus("location.status.application.active.spoofing", comment: "Application active")
                : Self.localizedStatus("location.status.application.applying", comment: "Application applying")
        case .active:
            let key = isSpoofing ? "location.status.application.active.spoofing" : "location.status.application.active.uncertain"
            applicationLabel = Self.localizedStatus(key, comment: "Application active")
        case .uncertain:
            applicationLabel = Self.localizedStatus("location.status.application.uncertain", comment: "Application uncertain")
        case .lost:
            applicationLabel = Self.localizedStatus("location.status.application.lost", comment: "Application lost")
        case .clearing:
            applicationLabel = Self.localizedStatus("location.status.application.clearing", comment: "Application clearing")
        case .failed:
            applicationLabel = Self.localizedStatus("location.status.application.failed", comment: "Application failed")
        }
        switch state.movement {
        case .idle:
            movementLabel = Self.localizedStatus("location.status.movement.idle", comment: "Movement idle")
        case .moving:
            movementLabel = Self.localizedStatus("location.status.movement.moving", comment: "Movement moving")
        case .paused:
            movementLabel = Self.localizedStatus("location.status.movement.paused", comment: "Movement paused")
        case .completed:
            movementLabel = Self.localizedStatus("location.status.movement.completed", comment: "Movement completed")
        }
        desiredCoordinateLabel = (state.stagedPick ?? state.desiredLocation)?.formattedShort ?? "—"
        appliedCoordinateLabel = current?.coordinate.formattedShort ?? (state.lastAcknowledgedReceipt == nil ? "—" : "Uncertain")
        deviceLifecycleLabel = deviceVisible ? "Device visible" : "No visible device"
        canApply = !hasUnresolvedClear && ready != nil && state.desiredLocation != nil && !Self.isBusy(state.application)
        canMove = !hasUnresolvedClear && isSpoofing && ready != nil
        if case .clearing = state.application {
            canClear = false
        } else {
            // Something may be on the device: a receipt, or an application that is not
            // idle. A selected or staged point alone was never sent (PRODUCT_REQUIREMENTS 5.2).
            let deviceMayHoldLocation: Bool = {
                if case .idle = state.application { return state.lastAcknowledgedReceipt != nil }
                return true
            }()
            // P0-4: after automatic recovery gave up, Clear is how the user ends it.
            canClear = hasUnresolvedClear || isAwaitingAutomaticReconnect
                || (isAutomaticReconnectExhausted && deviceMayHoldLocation)
                || (ready != nil && deviceMayHoldLocation)
        }
        let source = ready?.stableDeviceID ?? "unknown"
        let checksum = source.utf8.reduce(UInt32(5381)) { (($0 << 5) &+ $0) &+ UInt32($1) } & 0xFFFF
        let alias = String(format: "Device-%04X", checksum)
        let measuredName = Self.measuredTransportName(current?.measuredTransport ?? .unknown)
        let transport = ready.map { "\(Self.transportName($0.transport)) requested, measured \(measuredName)" } ?? "Unavailable"
        let endpoint = ready.map { $0.endpointClass == .direct ? "Direct" : "RSD" } ?? "Unavailable"
        let generation = ready?.generation ?? state.lastAcknowledgedReceipt?.sessionGeneration ?? 0
        let request = state.lastAcknowledgedReceipt.map { String($0.requestID.uuidString.suffix(4)) } ?? "—"
        let acknowledged = state.lastAcknowledgedReceipt.map { Self.acknowledgedTimeFormatter.string(from: $0.completedAt) } ?? "—"
        sessionDiagnostic = "\(alias) · \(transport) · \(endpoint) · generation \(generation) · request …\(request) · acknowledged \(acknowledged)"
    }
}

@main
struct PathChangerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState: AppState

    init() {
        _appState = StateObject(wrappedValue: AppState(
            startBackgroundServices: AppRuntimeEnvironment.allowsAutomaticStartup,
            locationInjector: LocationInjectorFactory.make(),
            ddiPreparerFactory: { DeveloperDiskImagePreparer.live(deviceManager: $0) },
            roadRouter: MapKitRoadRouter(),
            placeNameResolver: PlaceNameResolver(geocoder: CLGeocoderReverseGeocoder())
        ))
    }
    @StateObject private var tunneldManager = TunneldManager.shared
    @StateObject private var dependencyValidator = DependencyValidator.shared

    var body: some Scene {
        WindowGroup {
            if dependencyValidator.showsRepairView {
                DependencyErrorView(validator: dependencyValidator)
                    .onAppear {
                        appDelegate.terminationHandler = appState
                    }
            } else {
                ContentView()
                    .environmentObject(appState)
                    .environmentObject(tunneldManager)
                    .environment(\.updaterLaunch, appDelegate.updaterLaunch)
                    .defaultAppStorage(AppPreferences.store)
                    .frame(minWidth: WindowLayout.minimumContentSize.width, minHeight: WindowLayout.minimumContentSize.height)
                    .onAppear {
                        appDelegate.terminationHandler = appState
                        guard AppRuntimeEnvironment.allowsAutomaticStartup else {
                            return
                        }

                        Task {
                            await dependencyValidator.validateAll()
                        }
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // The app menu's Settings… shows the in-window panel (UX-4); there is no Settings window.
            CommandGroup(replacing: .appSettings) {
                Button(L10n.SettingsPanel.menuItem) { appState.isSettingsPanelShown = true }
                    .appShortcut(.openSettings)
            }

            // Check for Updates menu item (in App menu after About)
            CommandGroup(after: .appInfo) {
                CheckForUpdatesMenuButton(updaterLaunch: appDelegate.updaterLaunch)
            }

            CommandMenu("Location") {
                Button("Set Location...") {
                    appState.requestLocationSearchFocus()
                }
                .appShortcut(.setLocation)
                .disabled(!appState.acceptsWindowShortcuts)

                Button("Clear Location") { appState.requestClearLocation() }
                .appShortcut(.clearLocation)
                .disabled(!appState.canRequestClear)

                Divider()

                Button("Refresh Devices") { Task { await appState.refreshDevices() } }
                .appShortcut(.refreshDevices)
                .disabled(!appState.acceptsWindowShortcuts)
            }

            CommandMenu("Simulation") {
                Button("Start Simulation") { appState.requestLocationSearchDismiss(); Task { await appState.startSimulation() } }
                .appShortcut(.startSimulation)
                .disabled(!appState.canStartSimulation || !appState.acceptsWindowShortcuts)

                Button("Pause Simulation") { appState.pauseSimulation() }
                .appShortcut(.pauseSimulation)
                .disabled(!appState.canPauseSimulation || !appState.acceptsWindowShortcuts)

                Button("Stop Simulation") { Task { await appState.stopSimulation() } }
                .appShortcut(.stopSimulation)
                .disabled(!appState.isSimulating || !appState.acceptsWindowShortcuts)

                Divider()

                Menu("Speed") {
                    ForEach(SimulationSpeed.allCases, id: \.self) { speed in
                        Button(speed.displayName) {
                            appState.setSpeed(speed)
                        }
                    }
                }
            }
        }
    }

}

// MARK: - App State

/// Global application state with full simulation control
@MainActor
class AppState: ObservableObject, LocationTerminationHandling {

    // MARK: Domain State Managers
    //
    // AppState is becoming a composition root (ARCH-002). Device state has moved to
    // `device`; the properties below forward to it so views and tests keep working
    // unchanged. Views can migrate to observing the manager directly, one at a time.
    let device: DeviceStateManager
    let route: RouteStateManager
    let simulation: SimulationStateManager

    // MARK: Device State (forwarded to `device`)
    var selectedDevice: Device? {
        get { device.selectedDevice }
        set { device.selectedDevice = newValue }
    }
    var availableDevices: [Device] {
        get { device.availableDevices }
        set { device.availableDevices = newValue }
    }
    var isTunneldRunning: Bool {
        get { device.isTunneldRunning }
        set { device.isTunneldRunning = newValue }
    }
    var connectionStatus: ConnectionStatus {
        get { device.connectionStatus }
        set { device.connectionStatus = newValue }
    }

    var locationPresentation: LocationStatusPresentation {
        var presentationState = locationSessionCoordinator.state
        if locationClearTask != nil {
            presentationState.application = .clearing
            presentationState.movement = .idle
        }
        // P0-5/P0-5b: a held location the helper recorded before this launch and this
        // launch has not adopted (its connection unconfirmed, or the record ambiguous)
        // may still be on the phone: Uncertain, never Idle. Presentation only; the
        // coordinator is untouched.
        let unadopted = unadoptedRecordedLocation.flatMap { $0.deviceID == selectedDevice?.id ? $0 : nil }
        if presentationState.application == .idle, unadopted != nil {
            presentationState.application = .uncertain(lastReceipt: nil, reason: Self.unadoptedRecordedLocationReason)
        }
        let inputs = LocationPresentationInputs(
            state: presentationState,
            deviceVisible: selectedDevice != nil,
            hasUnresolvedClear: unresolvedClearSession != nil,
            isAwaitingAutomaticReconnect: isAwaitingAutomaticReconnect,
            isAutomaticReconnectExhausted: automaticReconnectExhaustion != nil,
            connectionUnconfirmed: unadopted?.reason == .connectionUnconfirmed
        )
        // Views read this many times per render (every chip, button and the map); build
        // it once per change of what it shows (GUI lag, 2026-11-03).
        if let cached = locationPresentationCache, cached.inputs == inputs { return cached.presentation }
        let presentation = LocationStatusPresentation(
            state: inputs.state,
            deviceVisible: inputs.deviceVisible,
            hasUnresolvedClear: inputs.hasUnresolvedClear,
            isAwaitingAutomaticReconnect: inputs.isAwaitingAutomaticReconnect,
            isAutomaticReconnectExhausted: inputs.isAutomaticReconnectExhausted,
            connectionUnconfirmed: inputs.connectionUnconfirmed
        )
        locationPresentationCache = (inputs, presentation)
        return presentation
    }

    /// Everything `locationPresentation` is built from.
    private struct LocationPresentationInputs: Equatable {
        let state: LocationSessionState
        let deviceVisible: Bool
        let hasUnresolvedClear: Bool
        let isAwaitingAutomaticReconnect: Bool
        let isAutomaticReconnectExhausted: Bool
        let connectionUnconfirmed: Bool
    }
    private var locationPresentationCache: (inputs: LocationPresentationInputs, presentation: LocationStatusPresentation)?

    /// P0-5/P0-5b: a held location the helper's record lists for a phone that this
    /// launch has not adopted, and why: the helper could not confirm its connection, or
    /// the record lists more than one session for the phone (ambiguous: never adopted,
    /// whatever the connection). Set by the record restore; ended by a restore that
    /// adopts it, a record with nothing for the phone, no helper, or any Clear.
    struct UnadoptedRecordedLocation: Equatable {
        enum Reason: Equatable { case connectionUnconfirmed, ambiguous }
        let deviceID: String
        let reason: Reason
    }
    @Published private(set) var unadoptedRecordedLocation: UnadoptedRecordedLocation?
    /// The last acknowledged receipt the coordinator subscription has judged.
    private var judgedAcknowledgedRequestID: UUID?

    /// P0-5c: only a receipt this session's provider acknowledged for the same phone
    /// proves the connection and replaces the recorded location. A receipt is judged
    /// once, in the state that commits it (so its ready session is the phone it was
    /// acknowledged for); a receipt still held later, including one held before the
    /// record was refused, proves nothing new. Another phone's receipt, a failed or a
    /// pending Move change nothing.
    private func endUnadoptedRecordOnAcknowledgedReceipt(in newState: LocationSessionState) {
        let receiptID = newState.lastAcknowledgedReceipt?.requestID
        guard receiptID != judgedAcknowledgedRequestID else { return }
        judgedAcknowledgedRequestID = receiptID
        guard let unadopted = unadoptedRecordedLocation,
              let receipt = newState.lastAcknowledgedReceipt, receipt.outcome == .applied,
              case .ready(let identity) = newState.connection,
              identity.stableDeviceID == unadopted.deviceID
        else { return }
        unadoptedRecordedLocation = nil
    }

    /// The Connection chip's words. With no device selected and nothing applied it reads
    /// Unavailable, except while PathChanger waits for the lost phone: discovery has
    /// deselected it then, and the chip says Reconnecting (PRODUCT_REQUIREMENTS 7.3).
    var connectionChipLabel: String {
        let status = locationPresentation
        guard selectedDevice == nil, status.appliedCoordinate == nil, !isAwaitingAutomaticReconnect else {
            return status.connectionLabel
        }
        return NSLocalizedString("location.status.connection.unavailable", comment: "No device connection state")
    }

    // MARK: Location State (forwarded to `simulation`)
    var currentLocation: LocationCoordinate? {
        get { simulation.currentLocation }
        set { simulation.currentLocation = newValue }
    }
    var targetLocation: LocationCoordinate? {
        get { simulation.targetLocation }
        set { simulation.targetLocation = newValue }
    }
    /// The last spoofed coordinate a confirmed Clear left as the start for the next mode
    /// (PRODUCT_REQUIREMENTS 5.2). It is staged, never applied: nothing is sent until the
    /// user starts a mode. Ends when any location is applied or a new point is staged.
    @Published private(set) var stagedStartAfterClear: LocationCoordinate?
    static let clearWithoutConnectionText =
        "The phone is not connected, so it could not be cleared. It may keep the spoofed location until it reconnects or restarts. To clear it, wait until the phone is back (press Reconnect tunnel on the tunnel button if the tunnel failed), then press Clear."
    /// A Clear of a session this Mac never held, after the helper confirmed it holds no
    /// connection to the phone: the held session ended with that connection.
    /// Finding 3 (owner-approved C1 text): a Clear over a connection that was not live.
    static let clearConnectionNotLiveText = NSLocalizedString(
        "clear.connectionNotLive.status", comment: "Clear could not confirm the phone ended the spoofed location")
    static let clearAfterConnectionEndedText =
        "The connection to the phone had ended, which ends the spoofed location. If the phone still shows it, reconnect and press Clear again."
    /// A Clear of a session this Mac never held when this app session could not start or
    /// adopt its location helper while the helper's record lists a held session: nobody
    /// could confirm the connection ended.
    static let clearHelperUnreachableText =
        "PathChanger could not reach its location helper, which may still hold the location. Quit and reopen PathChanger, then Clear."

    /// The line logged before Clear closes the helper's connection after a probe that did
    /// not report it connected. A timed-out probe may only have been slow, and closing it
    /// can trip the tunnel's health probe, so that case reads distinctly.
    static func unheldClearClosingLogLine(for status: HelperConnectionStatus) -> String {
        let timedOut = PersistentLocationBridge.PersistentBridgeError.timeout.localizedDescription
        if status == .notConnected(timedOut) {
            return "[Clear] Probe did not answer (timed out); closing the helper's connection, which ends any location held over it"
        }
        return "[Clear] No session on this Mac and the helper's connection is not live (" +
            LogRedaction.redactingDeviceIdentifiers(String(describing: status)) +
            "); closing it, which ends any location held over it"
    }
    /// Where the next Move leaves from: the applied location, or the start a Clear staged.
    var moveStartCoordinate: LocationCoordinate? {
        locationPresentation.appliedCoordinate ?? stagedStartAfterClear
    }
    var locationMarker: LocationMarker? {
        let presentation = locationPresentation
        return LocationMarker.resolve(
            applied: presentation.appliedCoordinate,
            // A receipt exists but is not current (lost, uncertain, older session): the
            // phone may still hold that point. Never "Staged": that says nothing was sent.
            uncertain: locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate,
            stagedStart: stagedStartAfterClear,
            desired: presentation.desiredCoordinate
        )
    }

    // MARK: Simulation State (forwarded to `simulation`)
    var isSimulating: Bool {
        get { simulation.isSimulating }
        set { simulation.isSimulating = newValue }
    }
    var isPaused: Bool {
        get { simulation.isPaused }
        set { simulation.isPaused = newValue }
    }
    var simulationSpeed: SimulationSpeed {
        get { simulation.simulationSpeed }
        set { simulation.simulationSpeed = newValue }
    }
    var activeMode: AppMode {
        get { simulation.activeMode }
        set {
            simulation.activeMode = newValue
            // A stop run belongs to its mode: leaving the mode ends it and holds the
            // stop (Auto jump used to keep running and jump back to stop 1 with no Move).
            // Progress is kept: coming back, Move continues where the run stood (owner
            // rule 2026-11-03; it used to start over at stop 1).
            if let run = stopRun, run.mode != newValue { endStopRun("left \(run.mode.rawValue)") }
            // Each mode keeps its own stops: the GUI's mode change shows the new mode's
            // and never edits a stop (owner rule 2026-11-03). A first visit is seeded from
            // the stops being left and starts at stop 1.
            if route.switchStops(to: newValue) { stopSequences[newValue] = nil }
        }
    }
    var autoSpeed: Bool {
        get { simulation.autoSpeed }
        set { simulation.autoSpeed = newValue }
    }
    var customSpeedMps: Double {
        get { simulation.customSpeedMps }
        set { simulation.customSpeedMps = newValue }
    }
    var updateFrequencyHz: Double {
        get { simulation.updateFrequencyHz }
        set { simulation.updateFrequencyHz = newValue }
    }
    var smoothTurns: Bool {
        get { simulation.smoothTurns }
        set { simulation.smoothTurns = newValue }
    }

    @Published var copiedFeedback: Bool = false

    // Jump-mode state lives with the route it indexes into.
    var jumpIndex: Int {
        get { route.jumpIndex }
        set { route.jumpIndex = newValue }
    }
    /// Compatibility view of Jump's stop settings (Go through = every stop).
    var autoJump: Bool {
        get { stopTravelSettings(for: .jump).progression == .automatic }
        set {
            var settings = stopTravelSettings(for: .jump)
            settings.progression = newValue ? .automatic : .onePerMove
            setStopTravelSettings(settings, for: .jump)
        }
    }
    /// Compatibility view of Jump's At each stop time; the Auto jump pause stays 1-60 s.
    var autoJumpPauseSeconds: TimeInterval {
        get { stopTravelSettings(for: .jump).holdSeconds }
        set {
            var settings = stopTravelSettings(for: .jump)
            settings.holdSeconds = min(max(newValue, 1), 60)
            setStopTravelSettings(settings, for: .jump)
        }
    }
    /// Distance per route update: the shown travel speed divided by the update rate, so
    /// Two-Spot and Multi-Spot travel at the speed the card displays.
    var routeStepMeters: Double {
        effectiveMetersPerSecond / max(updateFrequencyHz, 1)
    }

    // MARK: Stop-by-stop options (PRODUCT_REQUIREMENTS 3.6)

    /// Fetches the road path of one leg just before the run reaches it. Nil means
    /// straight lines (tests, previews).
    var legPathProvider: (@Sendable (LocationCoordinate, LocationCoordinate, SimulationSpeed) async -> LegPath)?

    /// Names the spoofed location on the map (PRODUCT_REQUIREMENTS 3.5). Nil in tests
    /// and previews, so nothing reaches Apple's geocoder there.
    let placeNameResolver: PlaceNameResolver?
    /// The planned route the map draws, from the same road router as the run's legs (so
    /// the run hits the router's cache). Without a router (tests, previews) travelled
    /// legs stay drawn as loading and nothing reaches Apple Maps.
    let routePreview: RoutePreviewModel
    /// The acknowledged points each stop mode travelled through since its progress last
    /// reset, for the map.
    let travelTrail: TravelTrail

    /// What the map's route preview of `mode` depends on; nil when it draws nothing.
    /// Uses the stops, options and directions the run of `mode` would use, and between
    /// Moves the leg the next Move drives from the held location (the Move's own origin;
    /// while its run moves, the run's steps would change the key at every update).
    func routePreviewKey(for mode: AppMode) -> RoutePreviewKey? {
        RoutePreviewPlanner.key(
            mode: mode,
            stops: displayStops(for: mode),
            held: currentLocation ?? stagedStartAfterClear,
            settings: stopTravelSettings(for: mode),
            travel: SimulationSpeed.directionsTravel(
                autoSpeed: autoSpeed,
                preset: simulationSpeed,
                metersPerSecond: effectiveMetersPerSecond
            ),
            origin: isStopRunActive(for: mode) ? nil : currentLocation,
            cursor: stopCursor(for: mode)
        )
    }
    /// Adapts a road router to the engine's leg seam: the road path, whether it follows
    /// roads, and the note the card shows when it does not.
    nonisolated static func roadLegPathProvider(
        _ router: any RoadRouting
    ) -> @Sendable (LocationCoordinate, LocationCoordinate, SimulationSpeed) async -> LegPath {
        { from, to, travel in
            let road = await router.route(from: from, to: to, travel: travel)
            return LegPath(points: road.points, followsRoads: road.followsRoads, note: road.note)
        }
    }

    /// The running stop run's next stop, time left and hold countdown; nil when no run
    /// is active.
    @Published private(set) var stopProgress: StopProgress?

    /// Two-Spot / Multi-Spot: the next stop of the active mode's run.
    var routeStopIndex: Int { route.stopCursor(for: activeMode).nextIndex }

    /// The stop cursor of `mode` (Jump's hop index and direction, or the Two-Spot /
    /// Multi-Spot cursor), for the card's "At stop" readout. Read-only.
    func displayStopCursor(for mode: AppMode) -> StopCursor {
        stopCursor(for: mode)
    }

    /// The stops the card's "At stop" and completion readouts index for `mode`: the
    /// cursor indexes the run's stops, which for Two-Spot with one spot start at the held
    /// location (review 2026-11-02-163337 issue 8). Jump indexes its hops; Two-Spot and
    /// Multi-Spot use the running run's stops, else the stops of a sequence that reached
    /// a stop (the rule `nextMoveStops` uses; a sequence that never did is resolved again
    /// by the next Move, review 2026-11-03 issue 6), else the route.
    /// Read-only.
    func displayStops(for mode: AppMode) -> [LocationCoordinate] {
        guard mode != .jump else { return route.stops(for: mode) }
        if let run = stopRun, run.mode == mode { return run.stops }
        if let sequence = stopSequences[mode], sequence.arrived { return sequence.stops }
        return route.stops(for: mode)
    }

    /// A stop run of `mode` is in progress (its live panel shows where it stands).
    func isStopRunActive(for mode: AppMode) -> Bool {
        stopRun?.mode == mode
    }

    /// The stops the next Move of `mode` runs through. A sequence that has reached a stop
    /// keeps the stops it began with (Two-Spot with one spot starts at the location held
    /// when it began); otherwise they are resolved now: Two-Spot with one spot leaves
    /// from the held location, or from the start a Clear staged (PRODUCT_REQUIREMENTS
    /// 3.3, 5.2). Reset with the stop index.
    func nextMoveStops(for mode: AppMode) -> Result<[LocationCoordinate], StopTravelPlanError> {
        if let sequence = stopSequences[mode], sequence.arrived { return .success(sequence.stops) }
        return StopTravelPlanner.runStops(
            mode: mode,
            route: route.stops(for: mode),
            held: currentLocation ?? stagedStartAfterClear,
            target: targetLocation
        )
    }

    func stopTravelSettings(for mode: AppMode) -> StopTravelSettings {
        route.stopTravelSettings(for: mode)
    }

    /// Changing a mode's options during its run ends the run and holds.
    func setStopTravelSettings(_ settings: StopTravelSettings, for mode: AppMode) {
        guard route.stopTravelSettings(for: mode) != settings else { return }
        route.setStopTravelSettings(settings, for: mode)
        if let run = stopRun, run.mode == mode { endStopRun("\(mode.rawValue) options changed") }
    }

    /// Pause a running stop run: the latest applied point holds, a hold countdown stops.
    func pauseMovement() {
        guard stopRun != nil, !isPaused else { return }
        pauseSimulation()
        Logger.info("[Stops] Paused", category: .session)
    }

    /// Resume a paused stop run from the latest acknowledged point and the step it was on.
    func resumeMovement() {
        guard stopRun != nil, isPaused, canBeginLocationOperation else { return }
        simulation.resumeSimulation()
        if case .paused(let mode) = locationSessionCoordinator.state.movement {
            locationSessionCoordinator.beginMovement(mode)
        }
        route.resumePlayback()
        Logger.info("[Stops] Resumed", category: .session)
    }

    // MARK: Route Playback (forwarded to `route`)
    var currentRoute: [LocationCoordinate] {
        get { route.currentRoute }
        set { route.currentRoute = newValue }
    }
    var routeProgress: Double {
        get { route.progress }
        set { route.progress = newValue }
    }
    var isLoadingRoute: Bool { route.isLoading }
    /// Compatibility view of the Two-Spot / Multi-Spot Repeat option (Loop or One way).
    var loopRoute: Bool {
        get { stopTravelSettings(for: loopMode).repeatMode != .oneWay }
        set {
            var settings = stopTravelSettings(for: loopMode)
            guard (settings.repeatMode != .oneWay) != newValue else { return }
            settings.repeatMode = newValue ? .loop : .oneWay
            setStopTravelSettings(settings, for: loopMode)
        }
    }
    private var loopMode: AppMode { activeMode == .twospot ? .twospot : .route }

    // MARK: Joystick State (forwarded to `simulation`)
    var joystickDirection: CGPoint {
        get { simulation.joystickDirection }
        set { simulation.joystickDirection = newValue }
    }
    var joystickSpeed: Double {
        get { simulation.joystickSpeed }
        set { simulation.setJoystickSpeed(newValue) }
    }
    /// Heading of the last acknowledged joystick step. Releasing or disengaging the stick
    /// keeps it shown; the next movement replaces it and a successful Clear forgets it
    /// (PRODUCT_REQUIREMENTS 3.5, owner decision 2026-11-02).
    @Published private(set) var lastJoystickHeadingDegrees: Double?

    // MARK: UI State
    /// AUDIT-18: Location › Set Location… (⌘L) asks the window to focus the location search. The
    /// window observes this token and moves focus on every change; each request is a new value, so
    /// a repeated ⌘L is seen. It replaces a flag the menu set and nothing read.
    @Published private(set) var locationSearchFocusRequest: Int = 0

    /// Asks the window to focus the location search, never behind the Settings panel.
    func requestLocationSearchFocus() {
        guard acceptsWindowShortcuts else { return }
        locationSearchFocusRequest &+= 1
    }

    /// Explicit user-initiated location starts (menu ⌘Space, Joystick engage) dismiss Search
    /// without firing on background reconnect or stop-run receipts.
    @Published private(set) var locationSearchDismissRequest: Int = 0
    func requestLocationSearchDismiss() { locationSearchDismissRequest &+= 1 }

    /// The centred in-window Settings panel is shown (ContentView owns it). The joystick's
    /// arrow keys and the window's location and simulation shortcuts never act behind it
    /// (review 2026-11-04 round 2 issue 8).
    @Published var isSettingsPanelShown: Bool = false
    /// AUD2-3: the one "Return to real GPS?" confirmation (ContentView shows it).
    @Published var isClearConfirmationShown = false
    @Published var showRouteImport: Bool = false
    @Published var showOnboarding: Bool = false
    private(set) var firstRunGuidance = FirstRunGuidance.hidden
    @Published var lastError: String? {
        // Every assignment, wherever it is made, reaches the log (live 2026-11-01:
        // a failed Clear left no trace).
        didSet {
            if let lastError, lastError != oldValue {
                Logger.error("[Error] " + LogRedaction.redactingDeviceIdentifiers(lastError), category: .session)
            }
        }
    }
    @Published var statusMessage: String? {
        didSet {
            if let statusMessage, statusMessage != oldValue {
                Logger.info("[Status] " + LogRedaction.redactingDeviceIdentifiers(statusMessage), category: .session)
            }
        }
    }

    // MARK: Statistics (forwarded to `simulation`)
    var injectionStats: InjectionStats {
        get { simulation.injectionStats }
        set { simulation.injectionStats = newValue }
    }

    // MARK: iOS 18+ Warning State
    /// Tracks device IDs that have already shown the iOS 18+ toast in this session
    private var shownIOS18WarningDeviceIds: Set<String> = []

    // MARK: Reliability State (forwarded to `device`)
    var isUSBConnected: Bool {
        get { device.isUSBConnected }
        set { device.isUSBConnected = newValue }
    }
    var isWiFiTransportAvailable: Bool {
        get { device.isWiFiTransportAvailable }
        set { device.isWiFiTransportAvailable = newValue }
    }
    // MARK: Shared Managers
    let errorHandler: ErrorHandler
    let locationSessionCoordinator: LocationSessionCoordinator

    var routeLibrary: RouteLibraryManager { route.routeLibrary }

    // Forwarded so existing call sites keep resolving.
    var deviceManager: DeviceManager { device.deviceManager }

    // MARK: Private
    private let locationBridge: DevLocationBridge
    private let locationInjector: any LocationInjecting
    private let managedLocationSessionSource: any ManagedLocationSessionSource
    private let tunnelQuitController: any TunnelQuitControlling
    private let routeDelay: @MainActor @Sendable (TimeInterval) async -> Void
    /// DDI mount gate for the injection path. Armed via `ddiPreparerFactory`
    /// at the production entry point; nil in tests/previews so no device
    /// commands run outside the real app.
    private let ddiPreparer: DeveloperDiskImagePreparer?
    /// Requests in flight: the mode that applied each, the stop it arrives at (the
    /// stop index advances only when that receipt is acknowledged), and, for a travelled
    /// step the map's trail draws, the mode's progress epoch its run began with.
    private var pendingApplications: [UUID: PendingApplication] = [:]
    private struct PendingApplication {
        let mode: AppMode
        let stopArrival: StopArrival?
        /// The mode's stop-progress epoch when the travelled run began; nil when the step
        /// draws no trail. Every trail erase (a stop edit, Reset Route, a load or import,
        /// a confirmed Clear) also resets that progress, so a receipt landing after one
        /// (audit R4) is held but not drawn: the erased trail stays erased. A plain Stop
        /// keeps the epoch, so the run's last step is still drawn.
        var trailEpoch: Int?
    }
    /// Where a run stands once an arrival is acknowledged.
    private struct StopArrival {
        let cursor: StopCursor
        /// The stops when the run began: an arrival on edited stops does not move the index.
        let routeSnapshot: [LocationCoordinate]
        /// The mode's progress epoch with `routeSnapshot`: a reset since (even one whose
        /// stops were rebuilt to extend the snapshot) means the arrival is stale.
        let progressEpoch: Int
        /// The stop reached and the run's stop count, for the log.
        let stopIndex: Int
        let totalStops: Int
    }
    /// The one stop-by-stop run (Jump, Two-Spot, Multi-Spot) in progress.
    private struct StopRun {
        let id: UUID
        let mode: AppMode
        let stops: [LocationCoordinate]
        let routeSnapshot: [LocationCoordinate]
        /// The mode's progress epoch when the run began, with `routeSnapshot`.
        let progressEpoch: Int
        let settings: StopTravelSettings
    }
    private var stopRun: StopRun?
    /// A stop mode's run stops between Moves.
    private struct StopSequence {
        var stops: [LocationCoordinate]
        /// An arrival of this sequence was acknowledged, so later Moves keep `stops`
        /// (Two-Spot with one spot began at the location held then).
        var arrived: Bool
    }
    /// Per stop mode; reset with the stop index (a stop edit, Reset Route, a confirmed
    /// Clear), never by Stop, Pause, an option change, a mode change or a loss.
    private var stopSequences: [AppMode: StopSequence] = [:]
    /// A paused run waits here until Resume, Stop, Clear or cancellation.
    private var pauseWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var applicationTasks: [UUID: Task<LocationInjectionReceipt, Error>] = [:]
    @Published private var locationClearTask: Task<Void, Never>?
    @Published private var unresolvedClearSession: LocationSessionIdentity?
    private var locationOperationGeneration: UInt64 = 0
    /// Advanced by every action that supersedes the held location: every Clear (any
    /// outcome), Stop Tunnel, Stop while reconnecting and every explicit apply or Move.
    /// A location a replaced helper held is restored only while this is unchanged since
    /// the bridge first saw that helper's record (review 2026-11-03 reconnect-audit-fixes
    /// issue 1).
    private var locationSupersedeGeneration: UInt64 = 0
    private var simulationTask: Task<Void, Never>? {
        didSet {
            isMovementEngineRunning = simulationTask != nil
            // Whatever ended the engine (Stop, Clear, a loss, the joystick) ended its run.
            if simulationTask == nil {
                if stopRun != nil {
                    Logger.info(StopRunLog.ended("the movement stopped (Stop, Clear or a connection loss)"), category: .session)
                }
                stopRun = nil
                stopProgress = nil
                // Ending a run cancels its task without awaiting it; its last apply may
                // still be at the bridge. The next stop Move waits for it to unwind.
                if let oldValue { unwindingEngineTask = oldValue }
            }
        }
    }
    /// The engine task last ended (cancelled or finished), until a Move has awaited it.
    private var unwindingEngineTask: Task<Void, Never>?
    /// A stop Move is waiting for the previous run's task to unwind.
    private var isAwaitingEngineUnwind = false
    private var routePlaybackID: UUID?
    private var joystickTask: Task<Void, Never>?
    /// The one joystick engagement in flight: a drag sends many direction samples, and
    /// each used to spawn its own start until the first injection returned.
    private var joystickStartTask: Task<Void, Never>?
    private var joystickStartID: UUID?
    /// A Teleport or single Jump hop started by Move is still applying.
    private var isOneShotMoveInFlight = false
    private var stopSimulationEpoch: UInt64 = 0  // a user Stop or quit during a wait wins (BL-004)
    /// A Move is waiting on a Developer Disk Image check or mount that was not cached.
    private var isPreparingDeviceForLocation = false
    /// A route or stop run is running (from Move until it ends). The Move button
    /// shows Stop for this whole time, not only after the first acknowledged point.
    @Published private(set) var isMovementEngineRunning = false
    private var isStartingJoystick = false
    /// Bumped by Stop movement: a start still in flight must not engage afterwards.
    private var joystickEngagementID: UInt64 = 0
    private var joystickDeliveryID: UUID?
    private let automaticRecoveryEnabled: Bool
    private var locationRecoveryTask: Task<Void, Never>?
    private var lastLocationRecoveryResult: LocationSessionTransitionError?
    private var bridgeEventTask: Task<Void, Never>?
    private var persistentBridgeEventTask: Task<Void, Never>?
    private var tunnelReconnectTask: Task<Void, Never>?
    private var deviceSelectionTask: Task<Void, Never>?
    private var deviceSelectionID: UUID?
    private var deviceSelectionTarget: (id: String, connectionType: ConnectionType)?
    private(set) var stopCloseObservationTask: Task<Void, Never>?
    /// Automatic reconnect (PRODUCT_REQUIREMENTS §7.3): waits for a lost phone and runs
    /// one bounded recovery burst when it is visible again (or on a slow fallback timer).
    private let automaticReconnect: AutomaticReconnectEnvironment
    private var automaticReconnectTask: Task<Void, Never>?
    /// Bumped whenever a wait starts or is cancelled, so an ended loop never clears a newer one.
    private var automaticReconnectID: UInt64 = 0
    private let automaticReconnectWaiter = AutoReconnectWaiter()
    /// True from the moment PathChanger waits for the lost phone until its held location
    /// is reapplied (or the wait is cancelled), bursts included.
    @Published private(set) var isAwaitingAutomaticReconnect = false
    /// P0-4: automatic recovery stopped at its budget's limit; the location reads
    /// Uncertain until an explicit Start, Reconnect tunnel, Reapply location or Move.
    @Published private(set) var automaticReconnectExhaustion: AutoReconnectBudget.Limit?
    /// P0-4: the bursts and time automatic recovery has used since the loss.
    private var automaticReconnectBudget: AutoReconnectBudget?
    /// Stop Tunnel or Clear since the last explicit Start, Move, Reconnect tunnel or
    /// Reapply location: the user ended the connection or the location, so nothing
    /// reconnects behind their back.
    private(set) var isAutomaticReconnectLatchedByUser = false
    /// Reopens the tunnel itself after a loss the user did not cause (live 2026-11-03),
    /// whether or not a location is held. Clear does not stop it; Stop Tunnel does.
    private let tunnelAutoReconnect: TunnelAutoReconnectEnvironment
    let tunnelAutoReconnector: TunnelAutoReconnector
    /// Browses for RemotePairing adverts only while a tunnel or location reconnect is
    /// armed (no constant LAN browsing); an advert is a hint for both, never visibility.
    /// Nil wherever background services are off, unless a test injects one.
    private let remotePairingAdvertBrowser: (any RemotePairingAdvertBrowsing)?
    private var isBrowsingRemotePairingAdverts = false
    /// Waits out `RemotePairingBrowseRestart.delay` after a failed browse.
    private let remotePairingBrowseRestartSleeper: any RecoverySleeping
    private var remotePairingBrowseRestartTask: Task<Void, Never>?
    /// Failed browses since the reconnect armed.
    private var remotePairingBrowseFailures = 0
    /// Advert-only wakes of the location wait: the first after arming, then one per window.
    private var locationAdvertHints = RemotePairingAdvertHintLimiter()
    /// Set by Quit: the browser never starts again.
    private var isRemotePairingBrowsingShutDown = false
    /// Reconnect tunnel is in flight: further clicks wait for it.
    @Published private(set) var isReconnectingTunnel = false
    /// Reapply location is in flight: the button says so and further clicks wait for it.
    private var locationReapplyTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    // MARK: Computed Properties

    var canStartSimulation: Bool {
        canBeginLocationOperation && simulation.canStartSimulation
    }

    private var lastClearNotSent = false
    private var canBeginLocationOperation: Bool { locationClearTask == nil && unresolvedClearSession == nil }
    private var canEnterPlannedApplication: Bool { canBeginLocationOperation && !locationSessionCoordinator.hasActiveNonQueuedApplication }
    private func beginCoordinatedApplication() throws -> LocationApplicationRequest {
        let superseded = locationSessionCoordinator.queuedPendingRequestID
        let request = try locationSessionCoordinator.beginApplication(supersedingPending: superseded != nil)
        if let superseded { pendingApplications.removeValue(forKey: superseded) }
        return request
    }
    private static let waitingForLocationApplicationText = "The location is still applying. Press Move again when it finishes."
    private func refuseMoveWhileStandaloneApplicationPending() -> Bool {
        guard !isMovementEngineRunning, unwindingEngineTask == nil, automaticReconnectTask == nil, locationRecoveryTask == nil,
              locationSessionCoordinator.hasActiveNonQueuedApplication else { return false }
        statusMessage = Self.waitingForLocationApplicationText
        Logger.info("[Move] Not started (\(activeMode)): a location application is still awaiting its receipt", category: .session)
        return true
    }
    private func handleRejectedReceipt(_ receipt: LocationInjectionReceipt, request: LocationApplicationRequest, mode: AppMode, result: LocationSessionTransitionError?) {
        let message = String(format: L10n.text("status.updateRejected", "Location update rejected: %@"), String(describing: result))
        Logger.error("[Apply] Receipt rejected (\(mode)): \(String(describing: result)); gen=\(receipt.sessionGeneration) transport=\(receipt.transport) endpoint=\(receipt.endpointClass) outcome=\(receipt.outcome)", category: .session)
        _ = locationSessionCoordinator.releaseRejectedPendingApplication(requestID: request.id, outcome: receipt.outcome, reason: message)
        pendingApplications.removeValue(forKey: request.id)
        isSimulating = locationSessionCoordinator.state.application.isActive
        statusMessage = message
    }
    private func handleApplyFailure(_ error: Error, mode: AppMode, ownRequestID: UUID?) {
        guard error as? LocationSessionTransitionError != .applicationAlreadyInProgress else { return }
        Logger.error("[Apply] Failed (\(mode)): " + LogRedaction.redactingDeviceIdentifiers(error.localizedDescription), category: .session, repeatKey: "AppState.apply.failed")
        if let requestID = ownRequestID ?? { if case .applying(let current, _) = locationSessionCoordinator.state.application { return current }; return nil }() {
            _ = locationSessionCoordinator.reject(requestID: requestID, error: error)
            pendingApplications.removeValue(forKey: requestID)
        }
        isSimulating = currentLocation != nil
        statusMessage = error.localizedDescription
    }

    /// Why a Clear blocks Move, if it does: the GUI must say so instead of claiming the
    /// device is not ready (live 2026-11-01).
    var moveBlockedByClear: LocationClearBlock? {
        if locationClearTask != nil { return .clearInProgress }
        if unresolvedClearSession != nil { return .clearUnresolved }
        return nil
    }

    /// Whether Stop Tunnel's latch refuses Move (G5 H1(a)). Read only when the tunnel reconnect
    /// is enabled: under test hosts and previews the tunnel is the shared live manager.
    var moveBlockedByStopLatch: Bool {
        tunnelAutoReconnect.isEnabled && tunnelAutoReconnect.tunnel.isStoppedByUser
    }

    /// G5 U3 W1: the latch holds and Stop's disconnect is not confirmed (only then does W1 claim it).
    var moveBlockedByStopLatchUnconfirmed: Bool {
        moveBlockedByStopLatch && tunnelAutoReconnect.tunnel.isStopDisconnectUnconfirmed
    }

    /// The device IDs Stop and Retry Disconnect may match a held session's hash against (G5 U2):
    /// listed, selected and pairing-record devices, each once, in that order.
    static func tunnelCandidateDeviceIDs(listed: [String], selected: String?, pairingRecords: [String]) -> [String] {
        var seen = Set<String>()
        return (listed + [selected].compactMap { $0 } + pairingRecords).filter { seen.insert($0).inserted }
    }

    var simulationStatusText: String {
        simulation.statusText
    }

    // MARK: Initialization

    init(
        startBackgroundServices: Bool = true,
        wireSharedServiceCallbacks: Bool = false,
        locationInjector: (any LocationInjecting)? = nil,
        managedLocationSessionSource: (any ManagedLocationSessionSource)? = nil,
        deviceManager: DeviceManager? = nil,
        ddiPreparerFactory: ((DeviceManager) -> DeveloperDiskImagePreparer)? = nil,
        tunnelQuitController: (any TunnelQuitControlling)? = nil,
        stopTravelSettingsDefaults: UserDefaults? = AppRuntimeEnvironment.isHostingTests ? nil : AppPreferences.store,
        roadRouter: (any RoadRouting)? = nil,
        firstRunGuidance: FirstRunGuidance = .resolved(store: AppPreferences.store, isHostingTests: AppRuntimeEnvironment.isHostingTests),
        placeNameResolver: PlaceNameResolver? = nil,
        automaticReconnect: AutomaticReconnectEnvironment? = nil,
        tunnelAutoReconnect: TunnelAutoReconnectEnvironment? = nil,
        remotePairingAdvertBrowser: (any RemotePairingAdvertBrowsing)? = nil,
        remotePairingBrowseRestartSleeper: (any RecoverySleeping)? = nil,
        routeDelay: @escaping @MainActor @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        let sharedBridge = DevLocationBridge()
        let sharedErrorHandler = ErrorHandler()
        let resolvedInjector: any LocationInjecting = locationInjector ?? sharedBridge
        let resolvedManagedSessionSource: any ManagedLocationSessionSource =
            managedLocationSessionSource ?? PersistentLocationBridge.shared
        let sessionCoordinator = LocationSessionCoordinator(injector: resolvedInjector)
#if DEBUG
        let usesScriptedInjector = resolvedInjector is ScriptedLocationInjector
#else
        let usesScriptedInjector = false
#endif
        let effectiveBackgroundServices = startBackgroundServices && !usesScriptedInjector

        self.locationBridge = sharedBridge
        self.locationInjector = resolvedInjector
        self.managedLocationSessionSource = resolvedManagedSessionSource
        self.tunnelQuitController = tunnelQuitController ?? TunneldManager.shared
        self.routeDelay = routeDelay
        self.automaticRecoveryEnabled = effectiveBackgroundServices
        // Off wherever background services are off (test hosts, previews): only an
        // explicit environment turns it on there.
        self.automaticReconnect = automaticReconnect ?? .live(isEnabled: effectiveBackgroundServices)
        let resolvedTunnelReconnect = tunnelAutoReconnect ?? .live(isEnabled: effectiveBackgroundServices)
        self.tunnelAutoReconnect = resolvedTunnelReconnect
        self.tunnelAutoReconnector = TunnelAutoReconnector(environment: resolvedTunnelReconnect)
        self.remotePairingAdvertBrowser = remotePairingAdvertBrowser
            ?? (effectiveBackgroundServices ? NetworkRemotePairingAdvertBrowser() : nil)
        self.remotePairingBrowseRestartSleeper = remotePairingBrowseRestartSleeper ?? TaskRecoverySleeper()
        self.errorHandler = sharedErrorHandler
        self.locationSessionCoordinator = sessionCoordinator
        self.device = DeviceStateManager(
            deviceManager: deviceManager,
            startBackgroundServices: effectiveBackgroundServices
        )
        let resolvedDDIDeviceManager = device.deviceManager
        self.ddiPreparer = ddiPreparerFactory.map { factory in
            factory(resolvedDDIDeviceManager)
        }
        self.route = RouteStateManager(
            routeLibrary: RouteLibraryManager(),
            settingsDefaults: stopTravelSettingsDefaults
        )
        self.legPathProvider = roadRouter.map(Self.roadLegPathProvider)
        self.routePreview = RoutePreviewModel(router: roadRouter)
        self.travelTrail = TravelTrail()
        self.placeNameResolver = placeNameResolver
        self.simulation = SimulationStateManager(
            locationBridge: sharedBridge,
            errorHandler: sharedErrorHandler,
            settingsDefaults: stopTravelSettingsDefaults
        )
        if usesScriptedInjector {
#if DEBUG
            sessionCoordinator.connectionReady(ScriptedLocationInjector.sessionIdentity)
#endif
        }

        // Cross-manager references.
        simulation.setDeviceStateManager(device)
        route.setSimulationStateManager(simulation)

        // Re-publish the managers' changes so views observing AppState still update.
        for publisher in [device.objectWillChange, route.objectWillChange, simulation.objectWillChange, sessionCoordinator.objectWillChange, tunnelAutoReconnector.objectWillChange, routePreview.objectWillChange, travelTrail.objectWillChange] {
            publisher
                .sink { [weak self] in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
        sessionCoordinator.$state
            .sink { [weak self] newState in self?.endUnadoptedRecordOnAcknowledgedReceipt(in: newState) }
            .store(in: &cancellables)

        simulation.onStatusMessage = { [weak self] message in
            self?.statusMessage = message
        }

        // Editing the stops (by any path) ends a stop run and holds the stop it reached.
        route.$currentRoute
            .sink { [weak self] newRoute in
                // Showing another mode's stops edits none (owner rule 2026-11-03).
                guard let self, newRoute != self.route.currentRoute,
                      self.route.stopListChange == .edit else { return }
                // The route's `currentRoute` didSet resets the shown mode's stop index
                // unless the edit keeps it; its remembered stops follow the same rule.
                // Appending keeps a sequence, which then runs through the new stops too
                // (Two-Spot's two stops are unchanged). Other modes' stops did not change.
                let old = self.route.currentRoute
                let mode = self.route.stopsMode
                if self.stopSequences[mode] != nil {
                    if !RouteStateManager.keepsStopProgress(mode, from: old, to: newRoute) {
                        self.stopSequences[mode] = nil
                    } else if mode != .twospot {
                        self.stopSequences[mode]?.stops = newRoute.filter(\.isValid)
                    }
                }
                // Each mode's trail shows how its kept progress got there; it goes when
                // that mode's progress resets. Only the shown mode's stops changed, so
                // only its trail can go.
                if !RouteStateManager.keepsStopProgress(mode, from: old, to: newRoute) {
                    self.travelTrail.reset(mode)
                }
                if let run = self.stopRun, newRoute != run.routeSnapshot {
                    self.endStopRun("the stops changed")
                }
            }
            .store(in: &cancellables)
        // Anything that lifts the pause (Resume, Stop, Clear, a loss) lets a paused run go;
        // the run's progress shows the pause whichever control set it.
        simulation.$isPaused
            .sink { [weak self] paused in
                guard let self else { return }
                if self.stopProgress != nil { self.stopProgress?.isPaused = paused }
                if !paused { self.releasePauseWaiters() }
            }
            .store(in: &cancellables)

        device.onDeviceSelected = { [weak self] selected in
            self?.handleDeviceSelected(selected)
        }

#if DEBUG
        if usesScriptedInjector {
            let stableDeviceID = ScriptedLocationInjector.sessionIdentity.stableDeviceID
            let scriptedDevice = Device(
                id: stableDeviceID,
                displayName: "Scripted iPhone",
                connectionType: .usb,
                productType: "iPhone16,2",
                productVersion: "18.0",
                deviceName: "Scripted iPhone"
            )
            device.availableDevices = [scriptedDevice]
            device.usbDirectDeviceIds = [stableDeviceID]
            device.selectDevice(scriptedDevice)
        }
#endif

        device.onTunnelActiveChanged = { [weak self] isActive in
            guard let self else { return }
            guard isActive else {
                Task { await self.locationBridge.stopTunnelDependentSimulation() }
                return
            }
            self.tunnelBecameLive()
        }

        device.onLocationSessionLoss = { [weak self] event in
            self?.handleLocationSessionLoss(event)
        }

        // The awaited phone is visible again over any live source. A paired placeholder
        // in the device list is not evidence (§7.3); the fallback timer covers sources
        // that never update.
        Publishers.CombineLatest3(device.$usbDirectDeviceIds, device.$wifiDirectDeviceIds, device.$networkAdvertisedDeviceIds)
            .sink { [weak self] usb, wifi, bonjour in
                guard let self else { return }
                // USB mode leaves out a Bonjour-only sighting (`reconnectVisibleDeviceIDs`).
                let visible = DeviceManager.reconnectVisibleDeviceIDs(
                    usb: usb, network: wifi, bonjour: bonjour, mode: self.deviceManager.connectionMode)
                // The tunnel reconnect watches the same live sources for the remembered phone.
                self.tunnelAutoReconnector.noteVisibleDevices(visible)
                guard let awaited = self.device.awaitedReconnectDeviceID, visible.contains(awaited) else { return }
                self.automaticReconnectWaiter.signalReachable()
            }
            .store(in: &cancellables)

        // Browse for RemotePairing adverts only while a reconnect is armed. The delivered
        // values are used: @Published sends before the property reads the new value.
        Publishers.CombineLatest(tunnelAutoReconnector.$isReconnecting, $isAwaitingAutomaticReconnect)
            .map { tunnel, location in tunnel || location }
            .removeDuplicates()
            .sink { [weak self] armed in self?.updateRemotePairingBrowsing(armed: armed) }
            .store(in: &cancellables)

        self.firstRunGuidance = firstRunGuidance
        self.showOnboarding = firstRunGuidance.presentsOnboarding

        wireSharedServiceCallbacksIfRequested(
            wireSharedServiceCallbacks,
            effectiveBackgroundServices: effectiveBackgroundServices,
            ddiDeviceManager: resolvedDDIDeviceManager
        )
        guard effectiveBackgroundServices || usesScriptedInjector else { return }

        if !usesScriptedInjector {
            bridgeEventTask = Task { [weak self, locationBridge] in
                let events = await locationBridge.events()
                for await event in events {
                    guard !Task.isCancelled else { break }
                    await self?.handleLocationBridgeEvent(event)
                }
            }
        }
        persistentBridgeEventTask = Task { [weak self, sessionCoordinator] in
            let events = await sessionCoordinator.events()
            for await event in events {
                guard !Task.isCancelled else { break }
                await self?.handleLocationBridgeEvent(event)
            }
        }

        setupErrorHandler()
    }

    // MARK: Manager Setup

    private func setupErrorHandler() {
        errorHandler.$currentError
            .compactMap { $0 }
            .sink { [weak self] error in
                self?.lastError = error.message
                if let suggestion = error.suggestion {
                    self?.lastError? += "\n\n\(suggestion)"
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Device Management (delegated to `device`)

    func refreshDevices() async {
        await device.refreshDevices()
        guard automaticRecoveryEnabled else { return }
        _ = await restoreManagedLocationSessionFromSource()
    }

    func checkTunneldStatus() async {
        await device.checkTunneldStatus()
    }

    func selectDevice(_ selected: Device) {
        device.selectDevice(selected)
    }

    /// Prepare for Wi-Fi (`WiFiPreparation`). With a location held nothing runs yet: the
    /// confirmation is returned for the device popover's dialog, and only
    /// `confirmWiFiPreparation` pairs and switches. Without one it runs at once.
    func prepareSelectedDeviceForWiFi() async -> WiFiPreparation.Confirmation? {
        guard selectedDevice != nil else {
            statusMessage = L10n.text("status.selectDeviceFirst", "Connect and select an iOS device first")
            return nil
        }
        switch WiFiPreparation.request(
            isLocationHeld: requiresLocationQuitDecision,
            preferredChoice: ConnectionChoice(connectionMode: deviceManager.connectionMode)
        ) {
        case .confirm(let confirmation):
            return confirmation
        case .run(let switchesToWiFi):
            await runWiFiPreparation(switchesToWiFi: switchesToWiFi)
            return nil
        }
    }

    /// Switch Now (or Prepare Now) in the Prepare for Wi-Fi dialog.
    func confirmWiFiPreparation(_ confirmation: WiFiPreparation.Confirmation) async {
        await runWiFiPreparation(switchesToWiFi: confirmation.switchesToWiFi)
    }

    /// The preparation's steps. Internal so tests record them instead of touching a phone.
    var wifiPreparationOperations: ((Device) -> WiFiPreparation.Operations)?

    private func runWiFiPreparation(switchesToWiFi: Bool) async {
        guard let selectedDevice else {
            statusMessage = L10n.text("status.selectDeviceFirst", "Connect and select an iOS device first")
            return
        }
        let operations = wifiPreparationOperations?(selectedDevice) ?? WiFiPreparation.Operations(
            pair: { [deviceManager] in try await deviceManager.prepareWiFi(for: selectedDevice) },
            switchToWiFi: { [deviceManager] in deviceManager.setConnectionMode(.wifi) },
            refresh: { [weak self] in await self?.refreshDevices() }
        )
        statusMessage = L10n.text("status.enablingWifi", "Enabling Wi-Fi connections…")
        let outcome = await WiFiPreparation.run(switchesToWiFi: switchesToWiFi, operations: operations)
        if case .failed(let message) = outcome {
            errorHandler.handle(DeviceError.connectionFailed(message), context: "Prepare Wi-Fi")
        }
        statusMessage = WiFiPreparation.status(for: outcome)
    }

    /// Start the selected tunnel mode against the selected device, when available.
    func startSelectedTunnel() async {
        guard !refusedWhileRuntimeChanges("Start Tunnel") else { return }
        // An explicit Start lifts a Stop's hold on automatic reconnect; a wait that is
        // already running keeps waiting (the phone may come back through this Start).
        liftAutomaticReconnectHoldByUser()
        await TunneldManager.shared.startTunnel(deviceId: tunnelTargetDeviceId())
    }

    /// Resolve the best device ID for tunnel startup.
    ///
    /// Wi‑Fi discovery can surface transport endpoints (IPv4/IPv6) alongside the actual
    /// device UDID. `remote start-tunnel` must receive a UDID; endpoint IDs make
    /// pymobiledevice3 report "Device is not connected".
    func tunnelTargetDeviceId() -> String? {
        guard let selectedDevice else { return nil }

        if ArgumentSanitizer.isValidDeviceUDID(selectedDevice.id) {
            return selectedDevice.id
        }

        // Prefer a matching discovered device that carries a real UDID.
        if let matched = availableDevices.first(where: {
            guard ArgumentSanitizer.isValidDeviceUDID($0.id) else { return false }
            return $0.deviceName == selectedDevice.deviceName
                || ($0.displayName == selectedDevice.displayName
                    && $0.productType == selectedDevice.productType
                    && $0.productVersion == selectedDevice.productVersion)
        }) {
            return matched.id
        }

        // If exactly one UDID is currently visible, it is the safest fallback.
        let visibleUDIDs = Set(
            availableDevices
                .map(\.id)
                .filter { ArgumentSanitizer.isValidDeviceUDID($0) }
        )
        if visibleUDIDs.count == 1 {
            return visibleUDIDs.first
        }

        // Final fallback: a previously prepared device UDID from Wi‑Fi bootstrap.
        if let preparedUDID = deviceManager.settings.string(forKey: "lastPreparedDeviceUDID"),
           ArgumentSanitizer.isValidDeviceUDID(preparedUDID) {
            return preparedUDID
        }

        return selectedDevice.id
    }

    // MARK: Reconnect tunnel / Reapply location (owner decision 2026-11-03)

    /// Reconnect tunnel, on the tunnel pill and in Settings after the tunnel failed. The
    /// tunnel controls own the tunnel and the location area no longer does: this reopens
    /// the tunnel through the no-stop path (a live tunnel is never restarted) and never
    /// sends a location. Like Start it is an explicit tunnel action, so it lifts a Stop's
    /// hold on automatic reconnect; whatever reapplies afterwards follows the automatic
    /// reconnect's own rules. A second click while one runs waits for it.
    func reconnectTunnel() async {
        guard !refusedWhileRuntimeChanges("Reconnect") else { return }
        if let tunnelReconnectTask {
            await tunnelReconnectTask.value
            return
        }
        let reconnect = Task { @MainActor in
            defer {
                tunnelReconnectTask = nil
                isReconnectingTunnel = false
            }
            liftAutomaticReconnectHoldByUser()
            await device.refreshDevices()
            await tunnelAutoReconnect.tunnel.reconnectTunnel(deviceId: tunnelTargetDeviceId())
        }
        tunnelReconnectTask = reconnect
        isReconnectingTunnel = true
        await reconnect.value
    }

    /// Whether the location area's Reapply location can run now, and why not.
    var locationReapplyAvailability: LocationReapplyAvailability {
        let state = locationSessionCoordinator.state
        return LocationReapplyAvailability.resolve(
            isReapplying: locationReapplyTask != nil,
            clearBlock: moveBlockedByClear,
            isTunnelLive: tunnelAutoReconnect.tunnel.lifecycleState == .running,
            // Only a location the phone held (a receipt) is reapplied. After a confirmed
            // Clear the last spot is staged with no receipt (PRODUCT_REQUIREMENTS 5.2).
            hasHeldLocation: state.lastAcknowledgedReceipt != nil && state.desiredLocation != nil
        )
    }

    /// Reapply location, in the location area: sends the held (or uncertain) location to
    /// the phone again over the current connection, through the normal apply path (active
    /// only once acknowledged). It never starts, restarts or stops the tunnel; without a
    /// live tunnel or a held location it does nothing (the button says why). A second
    /// click while one runs waits for it, and a Clear in progress is never interrupted.
    func reapplyLocation() async {
        if let locationReapplyTask {
            await locationReapplyTask.value
            return
        }
        guard locationReapplyAvailability.isAvailable else { return }
        let reapply = Task { @MainActor in
            await runReapplyLocation()
        }
        locationReapplyTask = reapply
        objectWillChange.send()
        await reapply.value
        locationReapplyTask = nil
        objectWillChange.send()
    }

    private func runReapplyLocation() async {
        // Reapply is explicit: it lifts a Stop's latch and replaces any automatic wait. A
        // Reapply that does not get the location back waits again (as after a burst).
        liftAutomaticReconnectHoldByUser()
        await stopAutomaticReconnect(reason: "Reapply location pressed")
        defer { armAutomaticReconnectIfEligible(afterFailedBurst: true) }
        // It supersedes an in-flight automatic recovery; cancelling first keeps the two
        // paths from driving the coordinator concurrently.
        locationRecoveryTask?.cancel()
        await locationRecoveryTask?.value
        locationRecoveryTask = nil

        if let selectedDevice {
            tunnelQuitController.resumeLocationCommands(for: selectedDevice.id)
        }
        guard prepareLocationSessionIfNeeded() else {
            statusMessage = L10n.text("status.selectDeviceToReapply", "Select the iOS device to reapply the location")
            return
        }
        // Those awaits can outlast a Clear, a lost tunnel or the held location itself.
        guard canBeginLocationOperation,
              tunnelAutoReconnect.tunnel.lifecycleState == .running,
              locationSessionCoordinator.state.lastAcknowledgedReceipt != nil,
              let desired = locationSessionCoordinator.state.desiredLocation else { return }
        await applyPlannedLocation(desired, mode: .teleport)
    }

    // MARK: Location Control

    /// Clears the simulated location. `reconcilingConnection` runs the post-Clear helper
    /// probe (`reconcileConnectionAfterConfirmedClear`); quit skips it, because it shuts
    /// the probed connection down right after the Clear (review 2026-11-01).
    func clearLocation(reconcilingConnection: Bool = true) async {
        if let locationClearTask {
            await locationClearTask.value
            return
        }
        locationOperationGeneration &+= 1
        // Every Clear, whatever its outcome, supersedes a location a replaced helper held.
        locationSupersedeGeneration &+= 1
        // Pressing Clear is how the user stops a wait for the lost phone (the GUI offers it
        // while waiting); the outcome is reported in those words below.
        let wasAwaitingReconnect = isAwaitingAutomaticReconnect
        // Clear is the user's "back to real GPS": even a Clear the phone cannot confirm
        // (no connection) must not be undone by an automatic reapply later.
        isAutomaticReconnectLatchedByUser = true
        // P0-4: Clear decides about the location now; the exhaustion words no longer apply.
        automaticReconnectBudget = nil
        automaticReconnectExhaustion = nil
        let sessionToClear: LocationSessionIdentity?
        if let unresolvedClearSession {
            sessionToClear = unresolvedClearSession
        } else if case .ready(let session) = locationSessionCoordinator.state.connection {
            sessionToClear = session
        } else {
            sessionToClear = nil
        }
        Logger.info(
            "[Clear] Start: " + (sessionToClear.map {
                "generation=\($0.generation) transport=\($0.transport) endpoint=\($0.endpointClass)"
            } ?? "no session")
                + (unresolvedClearSession != nil ? " (retrying an unresolved Clear)" : ""),
            category: .session
        )
        let clearing = Task { @MainActor in
            defer {
                // Backstop: no exit from Clear may leave the location phase Clearing. Clear
                // would stay disabled, Move refused and the record restore refused until
                // Stop Tunnel or a relaunch (review 2026-11-02-163337 issue 1).
                if locationSessionCoordinator.state.application == .clearing {
                    Logger.error(
                        "[Clear] Ended with the location phase still Clearing; recording it as a failed Clear",
                        category: .session
                    )
                    locationSessionCoordinator.failClear(reason: "The Clear did not complete")
                }
                // Whatever the outcome, and also when the Clear never reached the phone,
                // a replaced helper's held location is not reapplied later (review
                // 2026-11-03 issue 1). Dropped at the end: this Clear's own connect may
                // have replaced that helper.
                managedLocationSessionSource.discardInheritedHeldSessions()
                // P0-5: Clear decided about the recorded location, whatever its outcome.
                unadoptedRecordedLocation = nil
                locationClearTask = nil
            }
            let producers = [simulationTask, joystickTask, joystickStartTask, locationRecoveryTask, automaticReconnectTask, locationReapplyTask].compactMap { $0 }
            let applications = Array(applicationTasks.values)
            producers.forEach { $0.cancel() }
            applications.forEach { $0.cancel() }
            pendingApplications.removeAll()
            _ = locationSessionCoordinator.cancelPendingApplication()
            simulation.isSimulating = false
            simulation.isPaused = false
            route.pausePlayback()
            locationSessionCoordinator.stopMovement()
            // A step the phone applied while this Clear drained (its receipt is dropped,
            // Clear wins) was the last spoofed point: an applied receipt is device truth.
            var appliedDuringDrain: LocationInjectionReceipt?
            for application in applications {
                if case .success(let receipt) = await application.result, case .applied = receipt.outcome,
                   appliedDuringDrain.map({ receipt.completedAt >= $0.completedAt }) ?? true {
                    appliedDuringDrain = receipt
                }
            }
            for producer in producers {
                await producer.value
            }
            simulationTask = nil
            routePlaybackID = nil
            joystickTask = nil
            joystickDeliveryID = nil
            locationRecoveryTask = nil
            locationReapplyTask = nil
            simulation.isSimulating = false
            simulation.isPaused = false
            simulation.resetJoystick()
            joystickDirection = .zero
            route.pausePlayback()
            locationSessionCoordinator.stopMovement()

            // The point the device held, read once the producers drained (a step applied
            // during the drain is the newest), staged for the next mode if Clear succeeds.
            let lastSpoofed = appliedDuringDrain?.coordinate
                ?? locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate
                ?? currentLocation

            var clearError = await locationSessionCoordinator.clear(targetSession: sessionToClear)
            // The session the coordinator actually cleared: with none captured above (the
            // connection had failed), a provisional Ready the selection observer published
            // while the producers drained is the one it used.
            let attemptedSession = locationSessionCoordinator.lastClearTarget ?? sessionToClear
            var failureStatus: String?
            if clearError == .noHeldSession, let attemptedSession {
                // Nothing was sent: this Mac's injector holds no session for the one the
                // GUI showed Ready (a provisional session after a loss or a relaunch, live
                // 2026-11-02). Storing it as an unresolved Clear wedged Move: every retry
                // was refused the same way. The managed helper is the only holder of a
                // held DVT session, so it decides.
                let unheldOutcome = await endUnheldLocationSession(attemptedSession)
                switch unheldOutcome {
                case .clearedOverConnection:
                    locationSessionCoordinator.commitConfirmedClear()
                    clearError = nil
                case .connectionEnded, .connectionNotLive:
                    locationSessionCoordinator.commitClearWithoutHeldSession(
                        reason: "The connection to the phone had ended"
                    )
                    unresolvedClearSession = nil
                    simulation.currentLocation = nil
                    routeProgress = 0
                    lastJoystickHeadingDegrees = nil
                    statusMessage = (wasAwaitingReconnect ? "Stopped reconnecting. " : "")
                        + (unheldOutcome == .connectionNotLive ? Self.clearConnectionNotLiveText : Self.clearAfterConnectionEndedText)
                    return
                case .failed(let reason, let status):
                    locationSessionCoordinator.failClear(reason: reason)
                    clearError = .clearFailed
                    failureStatus = status
                }
            }
            if let error = clearError {
                if error == .clearUnconfirmed {
                    // P0-4: the phone acknowledged the Clear; only confirming it failed. The
                    // session ended, so nothing is held and Move is not blocked; the location
                    // reads uncertain and a retried Clear reaches the helper.
                    Logger.error("[Clear] Acknowledged but unconfirmed; the location is uncertain", category: .session)
                    unresolvedClearSession = nil
                    simulation.currentLocation = nil
                    routeProgress = 0
                    lastJoystickHeadingDegrees = nil
                    statusMessage = (wasAwaitingReconnect ? "Stopped reconnecting. " : "")
                        + Self.clearUnconfirmedText
                    return
                }
                if error == .clearUnavailable, sessionToClear == nil {
                    // No connection to the phone, so nothing could reach it. The location
                    // stays Uncertain (the phone may still hold it) and Move is not blocked:
                    // a retry has no session to clear and would wedge every later Move.
                    Logger.info(
                        "[Clear] Not sent: no connection to the phone"
                            + (wasAwaitingReconnect ? "; stopped waiting for it to come back" : ""),
                        category: .session
                    )
                    lastClearNotSent = true
                    statusMessage = (wasAwaitingReconnect ? "Stopped reconnecting. " : "")
                        + Self.clearWithoutConnectionText
                    return
                }
                let detail: String
                switch locationSessionCoordinator.state.application {
                case .failed(let reason): detail = "application failed: \(reason)"
                case .uncertain(_, let reason): detail = "application uncertain: \(reason)"
                case .lost(let reason): detail = "application lost: \(reason)"
                case .idle: detail = "application idle"
                case .applying: detail = "application applying"
                case .active: detail = "application active"
                case .clearing: detail = "application clearing"
                }
                Logger.error(
                    "[Clear] Failed with \(error); " + LogRedaction.redactingDeviceIdentifiers(detail) +
                    ". Move stays blocked until Clear succeeds.",
                    category: .session
                )
                unresolvedClearSession = attemptedSession
                // The user sees the reason the coordinator recorded, not its enum.
                if let failureStatus {
                    statusMessage = failureStatus
                } else if case .failed(let reason) = locationSessionCoordinator.state.application {
                    statusMessage = String(format: L10n.text("status.clearFailedReason", "Unable to clear location: %@. Press Clear again."), "\(reason)")
                } else {
                    statusMessage = L10n.text("status.clearFailed", "Unable to clear location. Press Clear again.")
                }
                return
            }
            Logger.info("[Clear] Succeeded; the device is back on its real location", category: .session)
            unresolvedClearSession = nil
            simulation.currentLocation = nil
            simulation.targetLocation = nil
            routeProgress = 0
            lastJoystickHeadingDegrees = nil
            // A confirmed Clear starts every stop mode over at stop 1 (owner rule
            // 2026-11-03); with nothing held, the next Move places it.
            resetStopProgress()
            statusMessage = L10n.text("status.locationCleared", "Location cleared")
            if let lastSpoofed { stageStartAfterConfirmedClear(lastSpoofed) }
        }
        locationClearTask = clearing
        await clearing.value
        if reconcilingConnection {
            await reconcileConnectionAfterConfirmedClear(of: sessionToClear)
        }
    }

    /// After a confirmed Clear the last spoofed point stays as the staged start for the
    /// next mode (PRODUCT_REQUIREMENTS 5.2): selected and targeted, never applied. The
    /// device holds nothing and no receipt exists, so Move is what sends it.
    private func stageStartAfterConfirmedClear(_ coordinate: LocationCoordinate) {
        guard coordinate.isValid else { return }
        stagedStartAfterClear = coordinate
        simulation.targetLocation = coordinate
        locationSessionCoordinator.select(coordinate, mode: activeMode.locationMode ?? .teleport)
        statusMessage = L10n.text("status.locationClearedStaged", "Location cleared. The last spot is staged for the next mode.")
    }

    private enum UnheldClearOutcome: Equatable {
        /// The helper cleared the phone over its open connection (device truth).
        case clearedOverConnection
        /// The helper holds no connection to the phone (or confirmed it closed one that
        /// no longer answered): the held session ended with it; unconfirmed on the phone.
        case connectionEnded
        /// Finding 3: the helper's connection was not live when it was closed (not used until the fix).
        case connectionNotLive
        /// The helper did not confirm either: a real Clear failure, retried by Clear.
        /// `status` replaces the generic "Press Clear again" message when a retry is not
        /// the advice.
        case failed(String, status: String? = nil)
    }

    /// Ends whatever the managed helper still holds for a session this Mac's injector
    /// never held. Unprivileged and bounded. A live connection is cleared over, not
    /// closed: closing it would fail the tunnel's health probe and report a tunnel error
    /// for a Clear. The Clear over it runs the bridge's normal Clear path, whose
    /// idempotent `connect_device` preflight can reopen the connection (bounded) if the
    /// link dropped after the probe. A connection that does not answer may still be kept
    /// by the helper (a timed-out probe keeps it), so it is closed, which ends any
    /// location held over it.
    /// The probe and the close answer without asking anyone when this app session never
    /// started or adopted the helper, so Clear first tries the unprivileged start/adopt;
    /// a helper it still cannot reach while the record lists a held session is reported
    /// as unconfirmed, never as an ended connection (review 2026-11-02-163337 issue 2).
    private func endUnheldLocationSession(_ session: LocationSessionIdentity) async -> UnheldClearOutcome {
        let deviceID = session.stableDeviceID
        var startError: Error?
        if !managedLocationSessionSource.isHelperRunning {
            do {
                try await managedLocationSessionSource.start()
            } catch {
                startError = error
                Logger.error(
                    "[Clear] No session on this Mac; starting or adopting the location helper failed: " +
                    LogRedaction.redactingDeviceIdentifiers(error.localizedDescription),
                    category: .session
                )
            }
        }
        guard managedLocationSessionSource.isHelperRunning else {
            if let refusal = startError as? ManagedRuntimeChangeError,
               managedLocationSessionSource.hasRecordedHeldSessions {
                return .failed(refusal.message, status: "Unable to clear location. " + refusal.message)
            }
            if managedLocationSessionSource.hasRecordedHeldSessions {
                Logger.error(
                    "[Clear] No session on this Mac and the location helper, whose record lists a held session, " +
                    "could not be reached; the Clear is unconfirmed",
                    category: .session
                )
                return .failed(
                    Self.clearHelperUnreachableText,
                    status: "Unable to clear location. " + Self.clearHelperUnreachableText
                )
            }
            Logger.info(
                "[Clear] No session on this Mac and no location helper holds one; nothing holds the location here",
                category: .session
            )
            return .connectionEnded
        }
        let status = await managedLocationSessionSource.deviceConnectionStatus(deviceID, transport: session.transport)
        if status == .connected {
            do {
                try await managedLocationSessionSource.clearLocationOverDeviceConnection(
                    deviceID, transport: session.transport, sessionGeneration: session.generation
                )
                Logger.info("[Clear] No session on this Mac; the helper cleared the phone over its open connection", category: .session)
                return .clearedOverConnection
            } catch {
                let reason = error.localizedDescription
                Logger.error(
                    "[Clear] No session on this Mac; the helper's Clear over its open connection failed: " +
                    LogRedaction.redactingDeviceIdentifiers(reason),
                    category: .session
                )
                return .failed(reason)
            }
        }
        Logger.info(Self.unheldClearClosingLogLine(for: status), category: .session)
        guard await managedLocationSessionSource.disconnectDevice(deviceID, transport: session.transport) else {
            Logger.error(
                "[Clear] No session on this Mac; the helper did not confirm its connection to the phone is closed",
                category: .session
            )
            return .failed("The location helper did not confirm that its connection to the phone is closed")
        }
        Logger.info(
            "[Clear] No session on this Mac and the helper holds no connection to the phone (" +
            LogRedaction.redactingDeviceIdentifiers(String(describing: status)) +
            "); the phone's location is not confirmed ended",
            category: .session
        )
        return .connectionNotLive
    }

    /// A loss reported while a Clear was out (a replaced helper connection, a transport
    /// change, a discovery gap) leaves the connection Lost, although the helper confirmed
    /// the Clear over that connection. After the Clear, the helper's own bounded probe
    /// decides: a live (replaced or reopened) connection is Ready again on the next
    /// generation, a dead one stays Lost. Never opens a connection.
    private func reconcileConnectionAfterConfirmedClear(of session: LocationSessionIdentity?) async {
        guard let session, unresolvedClearSession == nil,
              case .failed = locationSessionCoordinator.state.connection,
              let device = selectedDevice, device.id == session.stableDeviceID else {
            return
        }
        // The transport the device is selected on now (a replacement may have moved it).
        let transport: LocationTransport = device.connectionType == .usb ? .usb : .wifi
        let clearEpoch = locationOperationGeneration
        // The failure this probe may repair. A newer one (the health monitor, the bridge)
        // reported while the probe is out also leaves the connection failed; its epoch
        // tells them apart, so a probe answered just before the link died cannot publish
        // Ready over it.
        let failureEpoch = locationSessionCoordinator.connectionFailureEpoch
        let status = await managedLocationSessionSource.deviceConnectionStatus(
            session.stableDeviceID,
            transport: transport
        )
        guard status == .connected else {
            Logger.info(
                "[Clear] The connection stays lost after the Clear: " +
                LogRedaction.redactingDeviceIdentifiers(String(describing: status)),
                category: .session
            )
            return
        }
        // The probe awaited: a newer Clear, a Move, a re-selection or a newer loss may
        // have moved on.
        guard clearEpoch == locationOperationGeneration,
              failureEpoch == locationSessionCoordinator.connectionFailureEpoch,
              canBeginLocationOperation,
              !ownsLocationOperation,
              case .failed = locationSessionCoordinator.state.connection,
              selectedDevice?.id == session.stableDeviceID,
              (selectedDevice?.connectionType == .usb ? LocationTransport.usb : .wifi) == transport else { return }
        locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: session.stableDeviceID,
            transport: transport,
            endpointClass: .unresolved,
            generation: session.generation &+ 1
        ))
        Logger.info("[Clear] The helper's device connection is live; the connection is ready again", category: .session)
    }

    // MARK: Simulation Control

    func startSimulation() async {
        guard !refusedWhileRuntimeChanges("Move") else { return }
        guard canStartSimulation else {
            Logger.info("[Move] Not started (\(activeMode)): \(moveNotStartedReason)", category: .session)
            return
        }
        // A one-shot Move (Teleport, one Jump hop) still applying: a second click raced
        // it, replaced its pending request and hit the bridge's request gate.
        guard !isOneShotMoveInFlight else {
            if isPreparingDeviceForLocation {
                statusMessage = Self.stillPreparingDeviceForLocationText
                Logger.info("[Move] Not started (\(activeMode)): the iPhone is still being prepared for location", category: .session)
                return
            }
            Logger.info("[Move] Not started (\(activeMode)): a one-shot Move is still applying", category: .session)
            return
        }
        // Stop Tunnel's latch refuses Move before it changes anything: only a Start lifts it (G5 H1(a)).
        guard !moveBlockedByStopLatch else {
            Logger.info("[Location] Move refused: Stop latch active", category: .session)
            return
        }
        guard !refuseMoveWhileStandaloneApplicationPending() else { return }
        // Move is an explicit user action: it lifts a previous Stop Tunnel's block.
        if let selectedDevice {
            tunnelQuitController.resumeLocationCommands(for: selectedDevice.id)
        }
        // The next movement replaces the joystick's last heading (3.5).
        if activeMode != .joystick { lastJoystickHeadingDegrees = nil }
        // It also lifts Stop's or Clear's hold on automatic reconnect and replaces a wait
        // still running (its burst is awaited, so the two never drive the coordinator).
        liftAutomaticReconnectHoldByUser()
        // Lifting the latch must not let a location a replaced helper held through: the
        // Move supersedes it even if it is refused below before any apply ran (review
        // 2026-11-03 reconnect-audit-fixes issue 2).
        locationSupersedeGeneration &+= 1
        managedLocationSessionSource.discardInheritedHeldSessions()
        await stopAutomaticReconnect(reason: "Move pressed")
        // That await can last as long as a helper command already sent (up to its own
        // timeout): the phone, a Clear or the device may have changed meanwhile.
        guard canStartSimulation else {
            Logger.info("[Move] Not started (\(activeMode)): the device is not ready after the reconnect ended", category: .session)
            statusMessage = L10n.text("status.phoneNotReady", "The phone is not ready. Keep it unlocked and on this Wi‑Fi or connected by USB, then press Move again.")
            return
        }

        // Jump (with stops), Two-Spot and Multi-Spot run stop by stop (3.2-3.4, 3.6).
        switch activeMode {
        case .twospot, .route:
            await startStopMove()
            return
        case .jump where currentRoute.contains(where: \.isValid):
            await startStopMove()
            return
        case .teleport, .jump, .joystick, .settings:
            break
        }

        let plan = SimulationPlanner.plan(
            mode: activeMode,
            targetLocation: targetLocation,
            currentLocation: currentLocation,
            route: currentRoute,
            speed: simulationSpeed,
            jumpIndex: jumpIndex,
            stepMeters: routeStepMeters
        )
        let planKind: String
        switch plan {
        case .teleport: planKind = "teleport"
        case .route(let points): planKind = "route(\(points.count) points)"
        case .joystick: planKind = "joystick"
        case .failed(let message): planKind = "failed(\(message))"
        }
        Logger.info("[Move] \(activeMode): plan \(planKind)", category: .session)

        switch plan {
        case .teleport(let coordinate):
            // A one-shot Move replaces any engine still running (latest intent wins)
            // instead of racing it on the device.
            isOneShotMoveInFlight = true  // a second Move during the wait is refused (BL-006)
            defer { isOneShotMoveInFlight = false }
            guard await awaitUnwindingEngine(for: activeMode, endingRunningEngine: true) else { return }
            isPaused = false
            await applyPlannedLocation(coordinate, mode: activeMode)
        case .route:
            // Only Two-Spot and Multi-Spot plan routes, and they run stop by stop above.
            Logger.error("[Move] Unexpected route plan for \(activeMode)", category: .session)
        case .joystick(let start):
            await startJoystick(at: start)
        case .failed(let message):
            lastError = message
            statusMessage = message
        }
    }

    @discardableResult
    private func applyPlannedLocation(
        _ coordinate: LocationCoordinate,
        mode: AppMode,
        stopArrival: StopArrival? = nil,
        trailEpoch: Int? = nil
    ) async -> LocationInjectionReceipt? {
        guard canEnterPlannedApplication else {
            if locationSessionCoordinator.hasActiveNonQueuedApplication { statusMessage = Self.waitingForLocationApplicationText }
            Logger.info("[Apply] Skipped (\(mode)): Clear or active application in flight", category: .session)
            return nil
        }
        // An explicit apply (Move, Reapply location) supersedes a location a replaced
        // helper held, also when it fails or its own connect replaced that helper
        // (review 2026-11-03 issue 1), and also one a replacement still in flight keeps.
        locationSupersedeGeneration &+= 1
        managedLocationSessionSource.discardInheritedHeldSessions()
        defer { managedLocationSessionSource.discardInheritedHeldSessions() }
        let operationGeneration = locationOperationGeneration
        let locationMode = mode.locationMode ?? .teleport
        locationSessionCoordinator.select(coordinate, mode: locationMode)

        guard prepareLocationSessionIfNeeded() else {
            Logger.info("[Apply] Skipped (\(mode)): no ready location session", category: .session)
            isSimulating = false
            statusMessage = L10n.text("status.noReadySession", "No ready location session")
            return nil
        }

        // The caller's own request: a cancelled step must not cancel a newer one.
        var ownRequestID: UUID?
        do {
            let request = try beginCoordinatedApplication()
            ownRequestID = request.id
            pendingApplications[request.id] = PendingApplication(mode: mode, stopArrival: stopArrival, trailEpoch: trailEpoch)

            // Device-readiness gate before injection: with no mounted
            // personalized Developer Disk Image, DVT injection completes
            // without error but silently does not apply (live-proven
            // 2026-10-31 on iOS 27.2). A mount failure is a preparation
            // failure, not a connection loss — it must surface through the
            // honest rejection path below, never as connection state.
            if let ddiPreparer {
                guard let preparationUDID = selectedDevice?.id else {
                    throw DeviceError.deviceNotFound
                }
                // A check that is not cached can take minutes (a first helper mount
                // downloads and personalizes the image): say so instead of sitting silent
                // (review 2026-11-03 issue 4). A cached image says nothing.
                let showsPreparation = !(await ddiPreparer.isKnownMounted(udid: preparationUDID))
                if showsPreparation {
                    isPreparingDeviceForLocation = true
                    statusMessage = Self.preparingDeviceForLocationText
                    Logger.info("[Preparation] Preparing the iPhone for location: checking the Developer Disk Image (\(mode))", category: .device)
                }
                defer {
                    if showsPreparation {
                        isPreparingDeviceForLocation = false
                        if statusMessage == Self.preparingDeviceForLocationText
                            || statusMessage == Self.stillPreparingDeviceForLocationText {
                            statusMessage = nil
                        }
                    }
                }
                do {
                    try await ddiPreparer.ensureMounted(udid: preparationUDID)
                } catch {
                    Logger.error("[Preparation] DDI mount failed: \(error)", category: .device)
                    throw error
                }
            }

            // Stop, Clear or a mode change during the mount check: nothing was sent, so
            // nothing may be sent now (the phone used to move once more after Stop).
            if Task.isCancelled || locationClearTask != nil
                || operationGeneration != locationOperationGeneration {
                Logger.info("[Apply] Not sent (\(mode)): Stop, Clear or a mode change during preparation", category: .session)
                _ = locationSessionCoordinator.cancelPendingApplication(requestID: request.id)
                pendingApplications.removeValue(forKey: request.id)
                return nil
            }

            let application = Task { try await locationInjector.apply(request) }
            applicationTasks[request.id] = application
            defer { applicationTasks.removeValue(forKey: request.id) }
            let receipt = try await withTaskCancellationHandler {
                try await application.value
            } onCancel: {
                application.cancel()
            }
            guard locationClearTask == nil,
                  operationGeneration == locationOperationGeneration else {
                Logger.info("[Apply] Receipt dropped (\(mode)): Clear or a newer operation started", category: .session)
                _ = locationSessionCoordinator.cancelPendingApplication(requestID: request.id)
                pendingApplications.removeValue(forKey: request.id)
                return nil
            }
            if Task.isCancelled {
                // Stop or a mode change cancelled the producer mid round trip, but the
                // helper finished the command: an applied receipt is what the phone now
                // holds, so it is committed as held. Clear (above) still wins. Returning
                // nil ends the producer without resuming movement.
                if case .applied = receipt.outcome,
                   locationSessionCoordinator.accept(receipt) == nil {
                    Logger.info("[Apply] Cancelled after the device applied it (\(mode)); holding that point", category: .session)
                    commitAcknowledgedReceipt(receipt)
                } else {
                    Logger.info("[Apply] Cancelled (\(mode)); receipt outcome \(receipt.outcome)", category: .session)
                    _ = locationSessionCoordinator.cancelPendingApplication(requestID: request.id)
                    pendingApplications.removeValue(forKey: request.id)
                }
                return nil
            }
            let result = locationSessionCoordinator.accept(receipt)

            if result == nil {
                commitAcknowledgedReceipt(receipt)
                return receipt
            }
            if result == .noPendingRequest,
               locationSessionCoordinator.state.lastAcknowledgedReceipt?.requestID == receipt.requestID {
                commitAcknowledgedReceipt(receipt)
                return receipt
            }
            if result == .receiptNotApplied {
                Logger.info(
                    "[Apply] Queued (\(mode)); awaiting acknowledgement",
                    category: .session,
                    repeatKey: "AppState.apply.queued"
                )
                isSimulating = currentLocation != nil
                statusMessage = L10n.text("status.updateQueued", "Location update queued; awaiting acknowledgement")
                return nil
            }
            if result == .clearingInProgress {
                // A Clear owns the location dimension: this receipt changes nothing and
                // the Clear's own outcome decides what the GUI shows. No rejection text.
                Logger.info("[Apply] Receipt arrived while Clear was in progress (\(mode)); ignored", category: .session)
                pendingApplications.removeValue(forKey: request.id)
                return nil
            }

            handleRejectedReceipt(receipt, request: request, mode: mode, result: result)
            return nil
        } catch {
            guard locationClearTask == nil,
                  operationGeneration == locationOperationGeneration else {
                Logger.info(
                    "[Apply] Error ignored (\(mode)): Clear or a newer operation started: " +
                    LogRedaction.redactingDeviceIdentifiers(error.localizedDescription),
                    category: .session
                )
                return nil
            }
            if error is CancellationError {
                // Cancelled before the command reached the device (Stop, mode change,
                // loss): nothing was applied, so the previous truth stands.
                Logger.info("[Apply] Cancelled before reaching the device (\(mode))", category: .session)
                if let ownRequestID {
                    _ = locationSessionCoordinator.cancelPendingApplication(requestID: ownRequestID)
                    pendingApplications.removeValue(forKey: ownRequestID)
                }
                return nil
            }
            handleApplyFailure(error, mode: mode, ownRequestID: ownRequestID)
            return nil
        }
    }

    private func prepareLocationSessionIfNeeded() -> Bool {
        if case .ready = locationSessionCoordinator.state.connection {
            return true
        }
        guard let selectedDevice else { return false }

        let transport: LocationTransport = selectedDevice.connectionType == .usb ? .usb : .wifi
        let endpointClass: LocationEndpointClass = .unresolved
        let lastGeneration = locationSessionCoordinator.state.lastAcknowledgedReceipt?.sessionGeneration ?? 0
        locationSessionCoordinator.connectionReady(LocationSessionIdentity(
            stableDeviceID: selectedDevice.id,
            transport: transport,
            endpointClass: endpointClass,
            generation: lastGeneration + 1
        ))
        return true
    }

    /// Start or adopt the managed helper and restore the single session matching
    /// the currently selected device. Failure leaves the existing state unchanged.
    /// Runs from Refresh Devices: it never replaces a helper another build started
    /// (that would end the location it holds with no tunnel edge to reapply it; review
    /// 2026-11-04 issue 4). It says what it found, and Start takes that helper over.
    @discardableResult
    func restoreManagedLocationSessionFromSource() async -> Bool {
        do {
            try await managedLocationSessionSource.start(replacingHelperFromAnotherBuild: false)
        } catch {
            Logger.error(
                "[AppState] Managed helper unavailable during session restoration: \(error.localizedDescription)",
                category: .device
            )
            if case .helperFromAnotherBuildAwaitingStart? = error as? PersistentLocationBridge.PersistentBridgeError {
                statusMessage = error.localizedDescription
            }
            return false
        }

        guard let selectedDevice else { return false }
        return await restorePublishedManagedLocationSession(for: selectedDevice)
    }

    private func restorePublishedManagedLocationSession(for device: Device) async -> Bool {
        // Adopting the helper's record is for a relaunch or Preserve, when this app
        // session holds no location of its own. Run on every discovery sync, it dropped
        // the in-flight hop and set Movement to Idle in every moving mode (live
        // 2026-11-01).
        guard !ownsLocationOperation else { return false }
        // A Clear during the probe or adoption below makes the record read here stale:
        // adopting it showed a held location the phone no longer had.
        let clearEpoch = locationOperationGeneration
        guard let helperID = managedLocationSessionSource.adoptedHelperID else {
            unadoptedRecordedLocation = nil
            return false
        }
        let matches = managedLocationSessionSource.adoptedHelperSessions.filter {
            $0.matches(deviceID: device.id)
        }
        guard matches.count == 1, let session = matches.first else {
            // P0-5b: an ambiguous record is never adopted and always shown Uncertain.
            unadoptedRecordedLocation = matches.count > 1
                ? UnadoptedRecordedLocation(deviceID: device.id, reason: .ambiguous)
                : nil
            if matches.count > 1 {
                Logger.error(
                    "[AppState] Refusing ambiguous managed helper sessions for selected device",
                    category: .device
                )
            }
            return false
        }
        // The record can outlive a silently dropped link: restore only a location the
        // helper's connection still carries.
        let transport: LocationTransport = device.connectionType == .usb ? .usb : .wifi
        let status = await managedLocationSessionSource.deviceConnectionStatus(device.id, transport: transport)
        guard !Task.isCancelled else { return false }
        guard status == .connected else {
            Logger.info("[AppState] Not restoring a recorded location: \(status)", category: .device)
            // P0-5: shown Uncertain, unless this session started its own operation or a
            // Clear ran during the probe (both supersede the record).
            if !ownsLocationOperation, clearEpoch == locationOperationGeneration {
                unadoptedRecordedLocation = UnadoptedRecordedLocation(deviceID: device.id, reason: .connectionUnconfirmed)
            }
            return false
        }
        // The probe awaited; this session may have started its own operation meanwhile,
        // or run a whole Clear (which leaves it owning nothing again).
        guard !ownsLocationOperation, clearEpoch == locationOperationGeneration else { return false }
        let restored = await restoreManagedHelperSession(
            session,
            helperID: helperID,
            for: device,
            expectedClearEpoch: clearEpoch
        )
        if restored { unadoptedRecordedLocation = nil }
        return restored
    }

    /// This app session is applying, holding, clearing, moving or recovering a location
    /// itself. A recovery burst (or the wait that runs bursts) owns the session: its
    /// re-selection of the phone must not let the helper-record restore adopt over it.
    private var ownsLocationOperation: Bool {
        if simulationTask != nil || joystickTask != nil || joystickStartTask != nil
            || locationClearTask != nil || !applicationTasks.isEmpty
            || locationRecoveryTask != nil || automaticReconnectTask != nil {
            return true
        }
        switch locationSessionCoordinator.state.application {
        case .applying, .active, .clearing:
            return true
        case .idle, .uncertain, .lost, .failed:
            return false
        }
    }

    /// Restore provider-acknowledged held truth from an authenticated managed helper.
    /// This never resumes a route or joystick engine after relaunch.
    @discardableResult
    func restoreManagedHelperSession(
        _ session: ManagedLocationHelperSession,
        helperID: UUID,
        for device: Device,
        expectedClearEpoch: UInt64? = nil
    ) async -> Bool {
        guard !Task.isCancelled,
              selectedDevice?.id == device.id,
              session.matches(deviceID: device.id),
              let receipt = session.locationReceipt(helperID: helperID) else {
            return false
        }
        // An operation this session owns makes the record stale: refuse before the adapter
        // call, which writes the receipt into the adapter's generation tracker (a refusal
        // after it left adapter and coordinator disagreeing, review 2026-11-01). The caller
        // that read the record passes the Clear counter it saw then.
        let clearEpoch = expectedClearEpoch ?? locationOperationGeneration
        guard clearEpoch == locationOperationGeneration, !ownsLocationOperation else {
            Logger.info("[AppState] Not restoring a recorded location: this session owns a location operation", category: .device)
            return false
        }
        do {
            try await locationInjector.adoptManagedSession(
                receipt: receipt,
                stableDeviceID: device.id
            )
        } catch {
            Logger.error(
                "[AppState] Refusing managed session rejected by location adapter: \(error.localizedDescription)",
                category: .device
            )
            return false
        }
        // The adapter awaited: a device switch, task cancellation, Clear, or Move begun
        // meanwhile owns the location now. Undo the adapter's adoption so it does not keep
        // a session the coordinator refused (PR #29 review).
        guard !Task.isCancelled,
              selectedDevice?.id == device.id,
              clearEpoch == locationOperationGeneration,
              !ownsLocationOperation else {
            Logger.info("[AppState] Not restoring a recorded location: selection changed or a Clear/Move started meanwhile", category: .device)
            await locationInjector.abandonAdoptedSession(receipt, stableDeviceID: device.id)
            return false
        }

        let identity = LocationSessionIdentity(
            stableDeviceID: device.id,
            transport: receipt.transport,
            endpointClass: receipt.endpointClass,
            generation: receipt.sessionGeneration
        )
        guard locationSessionCoordinator.adoptHeldSession(
            identity: identity,
            receipt: receipt
        ) == nil else {
            await locationInjector.abandonAdoptedSession(receipt, stableDeviceID: device.id)
            return false
        }

        stagedStartAfterClear = nil
        simulation.currentLocation = receipt.coordinate
        simulation.targetLocation = receipt.coordinate
        simulation.isPaused = false
        simulation.isSimulating = true
        statusMessage = L10n.text("status.restoredHeld", "Restored held location from managed helper")
        return true
    }

    private func commitAcknowledgedReceipt(_ receipt: LocationInjectionReceipt) {
        // A success ends any run of repeated apply failures: write its count now.
        Logger.endRepeats(key: "AppState.apply.failed", category: .session)
        Logger.endRepeats(key: "AppState.apply.queued", category: .session)
        guard let pending = pendingApplications.removeValue(forKey: receipt.requestID) else { return }
        stagedStartAfterClear = nil
        let heldBefore = simulation.currentLocation
        simulation.currentLocation = receipt.coordinate
        simulation.targetLocation = receipt.coordinate
        // The map's trail of a travelled run: acknowledged points only, including the
        // run's last step when it lands after Stop (it is what the phone holds). Travel
        // that leaves from somewhere the trail does not end (a Teleport, a Joystick drive
        // or a Jump arrival moved the phone meanwhile) starts a new line at the held point.
        // A receipt landing after the mode's trail was erased is held above but not drawn.
        if let trailEpoch = pending.trailEpoch, route.stopProgressEpoch(for: pending.mode) == trailEpoch {
            travelTrail.record(receipt.coordinate, mode: pending.mode, after: heldBefore)
        }
        // A paused run stays paused when the point in flight lands.
        if stopRun == nil { simulation.isPaused = false }
        simulation.isSimulating = true

        // The stop index advances only on the acknowledged arrival at that stop, and only
        // while the mode's stops are the ones the run began with, or those with stops
        // appended (an append keeps progress, so a stop clicked while the hop was in
        // flight keeps the arrival; any other edit started progress over). A reset since
        // the hop was sent (an edit, a load, Reset Route, a confirmed Clear) wins even when
        // the stops were rebuilt to extend the snapshot: the epoch must be unchanged. It
        // advances also after a mode change: the phone reached the stop, and each mode
        // keeps its own stops and progress (owner rule 2026-11-03).
        if let arrival = pending.stopArrival {
            let stops = route.stops(for: pending.mode)
            guard route.stopProgressEpoch(for: pending.mode) == arrival.progressEpoch,
                  stops == arrival.routeSnapshot
                    || RouteStateManager.keepsStopProgress(pending.mode, from: arrival.routeSnapshot, to: stops) else { return }
            setStopCursor(arrival.cursor, for: pending.mode)
            stopSequences[pending.mode]?.arrived = true
            Logger.info(StopRunLog.reached(stop: arrival.stopIndex, of: arrival.totalStops), category: .session)
        }
    }

    var requiresLocationQuitDecision: Bool {
        hasCoordinatorHeldLocation || managedLocationSessionSource.hasRecordedHeldSessions
    }

    /// The held location rides a Bonjour lane (remote pairing or mobdev2): the helper's
    /// link-local tunnel ends shortly after the app that launched it quits (live
    /// 2026-11-03: 0.85 s), so Preserve and Quit cannot keep it. Read from the receipt
    /// this session holds, else from the sessions an adopted helper record lists.
    var preservedLocationEndsAfterQuit: Bool {
        if let channel = locationSessionCoordinator.state.lastAcknowledgedReceipt?.actualChannel {
            return channel.endsWithTheLaunchingApp
        }
        return managedLocationSessionSource.adoptedHelperSessions.contains {
            LocationDVTChannel(rawValue: $0.actualChannel).endsWithTheLaunchingApp
        }
    }

    /// A location this app session applied or restored (as opposed to one only listed
    /// in the helper record, e.g. before a Preserve relaunch found its device).
    private var hasCoordinatorHeldLocation: Bool {
        locationSessionCoordinator.state.lastAcknowledgedReceipt != nil
            || locationSessionCoordinator.state.application.isActive
            || !canBeginLocationOperation
    }

    func prepareForQuitWithoutLocation() async -> LocationQuitPreparationResult {
        await stopAutomaticReconnectForQuit()
        await stopSimulation()
        do { try await managedLocationSessionSource.shutdownHelper() } catch {
            if let reason = ManagedLocationHelperController.quitTunnelRetentionReason(for: error) {
                Logger.info("[Quit] Leaving location helper (\(reason)) running", category: .device)
                tunnelQuitController.retainTunnelForPreservedLocation()
                return .terminate
            }
            return .failed("Managed helper shutdown failed: \(error.localizedDescription)")
        }
        return await stopTunnelBeforeTerminating()
    }

    /// Stop and await the tunnel before AppKit exits (unless preserved or owned by another instance).
    private func stopTunnelBeforeTerminating() async -> LocationQuitPreparationResult {
        switch await tunnelQuitController.stopTunnelForQuit() {
        case .stopped: return .terminate
        case .failed(let reason): return .failed("The device tunnel did not stop: \(reason)")
        }
    }

    func prepareForQuit(_ choice: LocationQuitChoice) async -> LocationQuitPreparationResult {
        if choice != .cancel {
            await stopAutomaticReconnectForQuit()
        }
        switch choice {
        case .cancel:
            return .cancel

        case .preserveAndQuit:
            await stopSimulation()
            if !hasCoordinatorHeldLocation, managedLocationSessionSource.hasRecordedHeldSessions {
                // Preserved by an earlier session and not restored yet: leave the helper
                // and its tunnel exactly as they are.
                tunnelQuitController.retainTunnelForPreservedLocation()
                return .terminate
            }
            do {
                try await managedLocationSessionSource.start()
                try await managedLocationSessionSource.refreshAdoptedHelperSessions()
            } catch {
                return .failed("Unable to verify managed location ownership: \(error.localizedDescription)")
            }

            guard let selectedDevice,
                  let helperID = managedLocationSessionSource.adoptedHelperID,
                  let currentReceipt = locationSessionCoordinator.state.lastAcknowledgedReceipt else {
                return .failed("No acknowledged managed location session is available to preserve")
            }
            let matches = managedLocationSessionSource.adoptedHelperSessions.filter {
                $0.matches(deviceID: selectedDevice.id)
            }
            guard matches.count == 1,
                  let persistedReceipt = matches[0].locationReceipt(helperID: helperID),
                  persistedReceipt.requestID == currentReceipt.requestID,
                  persistedReceipt.sessionGeneration == currentReceipt.sessionGeneration,
                  persistedReceipt.coordinate == currentReceipt.coordinate,
                  persistedReceipt.transport == currentReceipt.transport,
                  persistedReceipt.actualChannel == currentReceipt.actualChannel,
                  persistedReceipt.endpointClass == currentReceipt.endpointClass else {
                return .failed("Managed helper ownership does not match the acknowledged location session")
            }
            // The helper process holds the location over its own connection; keep the
            // tunnel bookkeeping as-is so a relaunch adopts both again.
            tunnelQuitController.retainTunnelForPreservedLocation()
            return .terminate

        case .clearAndQuit:
            if hasCoordinatorHeldLocation {
                // No post-Clear connection probe: the helper is shut down next.
                lastClearNotSent = false
                await clearLocation(reconcilingConnection: false)
                if lastClearNotSent { return .clearNotSent(Self.clearWithoutConnectionText) }
                guard locationSessionCoordinator.state.lastAcknowledgedReceipt == nil,
                      !locationSessionCoordinator.state.application.isActive,
                      canBeginLocationOperation else {
                    return .failed(lastError ?? "Location Clear was not acknowledged")
                }
            } else {
                await stopSimulation()
            }
            // For a session this app never restored, stopping the helper ends its held
            // DVT session: that is the real Clear.
            do {
                try await managedLocationSessionSource.shutdownHelper()
            } catch {
                return .failed("Location cleared, but managed helper shutdown failed: \(error.localizedDescription)")
            }
            guard !managedLocationSessionSource.hasRecordedHeldSessions else {
                return .failed("The location helper is still holding a location; it could not be cleared")
            }
            return await stopTunnelBeforeTerminating()
        }
    }

    func pauseSimulation() {
        simulation.pauseSimulation()
        locationSessionCoordinator.pauseMovement()
        route.pausePlayback()
    }

    func resumeSimulation() {
        guard canBeginLocationOperation,
              locationSessionCoordinator.state.application.isActive else { return }
        simulation.resumeSimulation()
        if let mode = activeMode.locationMode {
            locationSessionCoordinator.beginMovement(mode)
        }
        route.resumePlayback()
    }

    func stopSimulation() async {
        stopSimulationEpoch &+= 1
        simulationTask?.cancel()
        joystickTask?.cancel()
        // A joystick start still in flight must not apply its start point after Stop.
        joystickStartTask?.cancel()
        simulationTask = nil
        routePlaybackID = nil
        joystickTask = nil
        joystickStartTask = nil
        joystickStartID = nil

        isPaused = false
        isSimulating = false
        joystickDirection = .zero
        // Only a movement that was actually running may complete: completing from
        // .idle fabricated a finished run the GUI then showed as done.
        switch locationSessionCoordinator.state.movement {
        case .moving, .paused:
            locationSessionCoordinator.completeMovement()
        case .idle, .completed:
            break
        }
        if route.playbackState.isActive {
            route.pausePlayback()
        }
    }

    // MARK: Route Playback

    func loadRoute(from coordinates: [LocationCoordinate]) {
        route.loadRoute(from: coordinates)
        resetShownStopProgressAfterLoad()
    }

    /// Loaded or imported stops start the shown mode over, even when they begin with the
    /// current stops (which the route observer would keep as an append) or are the same
    /// (owner rule 2026-11-03: import is a stop edit). A mode change does not come here.
    private func resetShownStopProgressAfterLoad() {
        let mode = route.stopsMode
        guard RouteStateManager.stopModes.contains(mode) else { return }
        if let run = stopRun, run.mode == mode { endStopRun("the stops were loaded") }
        route.resetStopProgress(for: mode)
        stopSequences[mode] = nil
        // The trail goes with its own mode's progress only (as for a stop edit).
        travelTrail.reset(mode)
    }

    /// A route is playing or paused mid-route: its stops must not change under it.
    private var isRouteMovementActive: Bool {
        switch locationSessionCoordinator.state.movement {
        case .moving, .paused:
            return simulationTask != nil || isPaused
        case .idle, .completed:
            return false
        }
    }

    /// Updates only local planning state. Device injection remains exclusively in
    /// `startSimulation`, which is invoked by the explicit Move action.
    func stageLocation(_ coordinate: LocationCoordinate, for mode: AppMode) {
        guard coordinate.isValid else { return }
        // Mode and capacity guards run before any planning state mutates: a rejected
        // click must not retarget the staged point or the coordinator's desired
        // location (a stale desired location is what Move would apply).
        switch mode {
        case .jump:
            guard !isRouteMovementActive else { return }
            guard currentRoute.count < mode.maxStops else {
                statusMessage = L10n.text("status.jumpLimit", "Jump holds 12 stops")
                return
            }
        case .twospot:
            guard !isRouteMovementActive else { return }
        case .route:
            guard !isRouteMovementActive else { return }
            guard currentRoute.count < mode.maxStops else {
                statusMessage = L10n.text("status.multiSpotLimit", "Multi-spot holds 24 stops")
                return
            }
        case .teleport, .settings, .joystick:
            break
        }
        targetLocation = coordinate
        if let locationMode = mode.locationMode {
            locationSessionCoordinator.stage(coordinate, mode: locationMode)
        }
        // A new point replaces a Clear's staged start, except in Two-Spot while one spot
        // is picked: the staged start is then where the traversal leaves from.
        if mode != .twospot { stagedStartAfterClear = nil }

        switch mode {
        case .teleport, .settings:
            loadRoute(from: [coordinate])
        case .jump:
            // Adding a stop never interrupts a Jump: each Move applies one hop.
            // (`isSimulating` is true after ANY applied location, so the old guard
            // silently dropped every stop clicked after a Teleport.)
            addRouteWaypoint(coordinate)
        case .twospot:
            // Two endpoints (PRODUCT_REQUIREMENTS 3.3): the first click is the start,
            // the second the destination; later clicks move the destination.
            if currentRoute.count >= 2 {
                route.removeLastWaypoint()
            }
            addRouteWaypoint(coordinate)
            if currentRoute.count >= 2 {
                stagedStartAfterClear = nil
                statusMessage = L10n.text("status.destinationSet", "Destination spot set")
            } else if currentLocation != nil {
                statusMessage = L10n.text("status.spotSetFromCurrent", "Spot set: Move travels there from the current location, or click a second spot")
            } else if stagedStartAfterClear != nil {
                statusMessage = L10n.text("status.spotSetFromStaged", "Spot set: Move travels there from the staged spot, or click a second spot")
            } else {
                statusMessage = L10n.text("status.startSpotSet", "Start spot set: click the destination")
            }
        case .route:
            addRouteWaypoint(coordinate)
        case .joystick:
            routeProgress = 0
            statusMessage = String(
                format: "Start set: %.4f, %.4f",
                coordinate.latitude,
                coordinate.longitude
            )
        }

        isPaused = false
    }

    /// Reverses the planned route and updates the selected destination without
    /// adding, replacing, or removing any waypoint.
    func reverseRoute(for mode: AppMode) {
        route.reverseRoute()
        guard let destination = currentRoute.last else { return }
        targetLocation = destination
        if let locationMode = mode.locationMode {
            locationSessionCoordinator.stage(destination, mode: locationMode)
        }
        isPaused = false
    }

    func addRouteWaypoint(_ coordinate: LocationCoordinate) {
        guard route.addWaypoint(coordinate) else { return }
        targetLocation = coordinate
        statusMessage = String(format: L10n.text("status.spotAdded", "Spot %@ added"), "\(currentRoute.count)")
    }

    func removeRouteWaypoint(at index: Int) {
        guard route.removeWaypoint(at: index) else { return }
        targetLocation = currentRoute.last
    }

    func moveRouteWaypoint(from source: Int, to destination: Int) {
        route.moveWaypoint(from: source, to: destination)
    }

    func removeLastRouteWaypoint() {
        guard let remaining = route.removeLastWaypoint() else { return }
        targetLocation = currentRoute.last
        statusMessage = remaining == 0 ? "All spots cleared" : "\(remaining) spots remaining"
    }

    func clearRoute() {
        if stopRun != nil {
            endStopRun("the stops were reset")
        } else {
            simulationTask?.cancel()
            simulationTask = nil
        }
        route.clearRoute()
        statusMessage = L10n.text("status.spotsCleared", "Spots cleared")
    }

    func importRoute(from url: URL) async {
        do {
            let count = try await route.importRoute(from: url)
            resetShownStopProgressAfterLoad()
            targetLocation = currentRoute.last
            lastError = nil
            statusMessage = String(format: L10n.text("status.importedPoints", "Imported %@ points"), "\(count)")
        } catch RouteLibraryError.emptyRoute {
            lastError = "GPX file needs at least two points"
            statusMessage = lastError
        } catch is CancellationError {
            // A newer import or a mode change came first; that is what the GUI shows.
            Logger.info("[Import] Dropped: a newer import or a mode change came first", category: .session)
        } catch {
            lastError = error.localizedDescription
            statusMessage = lastError
        }
    }

    // MARK: Stop-by-stop engine (Jump, Two-Spot, Multi-Spot; PRODUCT_REQUIREMENTS 3.2-3.4, 3.6)

    /// One Move in a stop mode: the next stop (one stop per Move) or every remaining stop
    /// (every stop automatically), travelled or jumped to per the mode's options.
    private func startStopMove() async {
        // A second Move while a run starts or runs is the double click, not a restart.
        guard !isMovementEngineRunning, stopRun == nil, !isAwaitingEngineUnwind else {
            Logger.info("[Move] Not started: the movement engine is already running", category: .session)
            return
        }
        let mode = activeMode
        // A run that an edit, Stop or a mode change ended is cancelled but may still be
        // finishing its last apply at the bridge: wait for it, so the new run never
        // overlaps it (the race the one-shot path hit). A cancelled run returns promptly:
        // pauses, countdowns and road fetches end on cancellation. A Clear meanwhile wins.
        guard await awaitUnwindingEngine(for: mode) else { return }
        let settings = stopTravelSettings(for: mode)
        // One path for Jump, Two-Spot and Multi-Spot (owner rule 2026-11-03): the Move
        // goes to the next stop not yet reached, from the held location. Stop, Pause, an
        // option change, a mode change and a loss keep the cursor; a finished One way run
        // starts over at stop 1 (the planner), reached per Getting there; with nothing
        // held the stop is placed.
        let stops: [LocationCoordinate]
        switch nextMoveStops(for: mode) {
        case .success(let resolved):
            stops = resolved
        case .failure(let error):
            failMove(mode, error.message)
            return
        }
        if stopSequences[mode]?.arrived != true {
            stopSequences[mode] = StopSequence(stops: stops, arrived: false)
        }
        let cursor = stopCursor(for: mode)
        let origin = currentLocation
        guard let firstLeg = StopTravelPlanner.firstLeg(stops: stops, origin: origin, cursor: cursor, settings: settings) else {
            failMove(mode, "Add a stop on the map")
            return
        }
        if let refusal = StopTravelPlanner.straightLineRefusal(
            stops: stops,
            origin: origin,
            cursor: cursor,
            settings: settings,
            metersPerSecond: effectiveMetersPerSecond,
            updateHz: updateFrequencyHz
        ) {
            failMove(mode, refusal.message)
            return
        }

        if StopTravelPlanner.isSingleImmediateJump(firstLeg, settings: settings) {
            // One teleport with no wait: the classic single hop, applied directly.
            Logger.info("[Move] \(mode): stop \(firstLeg.stopIndex + 1) of \(stops.count)", category: .session)
            Logger.info(
                firstLeg.from == nil
                    ? StopRunLog.placed(stop: firstLeg.stopIndex, of: stops.count)
                    : StopRunLog.legStart(
                        stop: firstLeg.stopIndex, of: stops.count, arrival: .jump, path: nil,
                        distanceMeters: firstLeg.from.map { Geo.distance(from: $0, to: firstLeg.to) } ?? 0, seconds: 0
                    ),
                category: .session
            )
            isPaused = false
            isOneShotMoveInFlight = true
            defer { isOneShotMoveInFlight = false }
            await applyPlannedLocation(
                firstLeg.to,
                mode: mode,
                stopArrival: StopArrival(
                    cursor: firstLeg.cursorAfter, routeSnapshot: currentRoute,
                    progressEpoch: route.stopProgressEpoch(for: mode),
                    stopIndex: firstLeg.stopIndex, totalStops: stops.count
                )
            )
            return
        }
        Logger.info(
            "[Move] \(mode): stop run from stop \(firstLeg.stopIndex + 1) of \(stops.count) " +
            "(\(settings.arrival), \(settings.jumpTiming), hold \(settings.holdSeconds) s, " +
            "\(settings.progression), \(settings.repeatMode))",
            category: .session
        )
        await runStops(mode: mode, stops: stops, firstLeg: firstLeg, settings: settings)
    }

    private func failMove(_ mode: AppMode, _ message: String) {
        Logger.info("[Move] \(mode): \(message)", category: .session)
        lastError = message
        statusMessage = message
    }

    private struct StopRunPace {
        /// One applied point per update.
        let interval: TimeInterval
        let metersPerSecond: Double
        let updateHz: Double
        /// The travel mode the leg's directions are asked for.
        let speed: SimulationSpeed
    }

    /// Runs one stop run to its end (or until Stop, Clear, a loss, a failed step, or a
    /// change of mode, stops or options). The speed and rate are frozen at Move: changing
    /// the rate mid-route changed the travelled speed (review 2026-11-01).
    private func runStops(
        mode: AppMode,
        stops: [LocationCoordinate],
        firstLeg: StopTravelLeg,
        settings: StopTravelSettings
    ) async {
        let operationGeneration = locationOperationGeneration
        let run = StopRun(
            id: UUID(), mode: mode, stops: stops, routeSnapshot: currentRoute,
            progressEpoch: route.stopProgressEpoch(for: mode), settings: settings
        )
        simulationTask?.cancel()
        joystickTask?.cancel()
        joystickTask = nil
        isPaused = false
        stopRun = run
        if mode != .jump {
            isSimulating = false
            route.beginAcknowledgedPlayback()
        }
        await locationBridge.setQueueStrategy(.sequential)
        guard stopRun?.id == run.id, locationClearTask == nil,
              operationGeneration == locationOperationGeneration else {
            if stopRun?.id == run.id {
                stopRun = nil
                Logger.info(StopRunLog.ended("a Clear came first"), category: .session)
            }
            return
        }

        let pace = StopRunPace(
            interval: 1.0 / max(updateFrequencyHz, 1),
            metersPerSecond: effectiveMetersPerSecond,
            updateHz: updateFrequencyHz,
            speed: SimulationSpeed.directionsTravel(
                autoSpeed: autoSpeed,
                preset: simulationSpeed,
                metersPerSecond: effectiveMetersPerSecond
            )
        )
        let provider = legPathProvider
        routePlaybackID = run.id
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.driveStopRun(run, firstLeg: firstLeg, pace: pace, provider: provider)
        }
        simulationTask = task
        await task.value
        if routePlaybackID == run.id {
            simulationTask = nil
            routePlaybackID = nil
        }
    }

    /// The engine: one leg at a time, fetching each leg's path just before it. The held
    /// location, route progress and the stop index follow acknowledged receipts only.
    private func driveStopRun(
        _ run: StopRun,
        firstLeg: StopTravelLeg,
        pace: StopRunPace,
        provider: (@Sendable (LocationCoordinate, LocationCoordinate, SimulationSpeed) async -> LegPath)?
    ) async {
        let movementMode = run.mode.locationMode ?? .multiSpot
        let tracksRouteProgress = run.mode != .jump
        var engaged = false
        var lastApplyStarted: Date?

        func isCurrent() -> Bool {
            !Task.isCancelled && stopRun?.id == run.id
        }

        func publish(
            _ phase: StopProgress.Phase,
            next: Int,
            legSecondsLeft: TimeInterval?,
            holdSecondsLeft: TimeInterval? = nil,
            heldStop: Int? = nil,
            total: TimeInterval? = nil,
            path: LegPath?
        ) {
            guard stopRun?.id == run.id else { return }
            stopProgress = StopProgress(
                nextStopIndex: next,
                totalStops: run.stops.count,
                legSecondsLeft: legSecondsLeft,
                holdSecondsLeft: holdSecondsLeft,
                heldStopIndex: heldStop,
                // A straight line is a fallback only when the router said why (its
                // same-place result has no note: nothing was missing). A road route's
                // own note (a detour, a long route) is shown as information.
                usesStraightLineFallback: path.map { !$0.followsRoads && $0.note != nil } ?? false,
                fallbackNote: path.flatMap { $0.followsRoads ? nil : $0.note },
                isPaused: isPaused,
                routeNote: path.flatMap { $0.followsRoads ? $0.note : nil },
                phase: phase,
                phaseSecondsTotal: total
            )
        }

        // Route progress (Two-Spot, Multi-Spot): acknowledged points over the points of
        // this lap (up to one leg per stop), estimated in straight lines until each leg's
        // path is known.
        var lapAcknowledged = 0
        var lapTotal = 0
        var lapLegsLeft = 0
        func beginLap(at first: StopTravelLeg, restart: Bool) {
            var legs = 0
            var total = 0
            var next: StopTravelLeg? = first
            while let current = next, legs < max(run.stops.count, 1) {
                total += StopTravelPlanner.estimatedPointCount(
                    for: current, settings: run.settings,
                    metersPerSecond: pace.metersPerSecond, updateHz: pace.updateHz
                )
                legs += 1
                next = StopTravelPlanner.leg(after: current, stops: run.stops, settings: run.settings)
            }
            lapAcknowledged = 0
            lapTotal = total
            lapLegsLeft = legs
            if restart {
                route.beginAcknowledgedPlayback()
                // A new lap begun while paused stays paused until Resume.
                if isPaused { route.pausePlayback() }
            }
        }

        /// Ends the run where it stands after a failed step; nothing more is sent. The
        /// run is over, so movement is not left Paused (there is nothing to resume) and a
        /// pause the user set ends with it. The last acknowledged point holds.
        func stopAfterFailure() {
            isSimulating = currentLocation != nil
            switch locationSessionCoordinator.state.movement {
            case .moving, .paused:
                locationSessionCoordinator.stopMovement()
            case .idle, .completed:
                break
            }
            if tracksRouteProgress { route.pausePlayback() }
            stopRun = nil
            stopProgress = nil
            isPaused = false
            Logger.info(StopRunLog.ended("a step failed; holding the last applied point"), category: .session)
        }

        /// Waits out `seconds` in ticks of at most 1 s, so Pause stops the countdown.
        func countdown(_ seconds: TimeInterval, report: (TimeInterval) -> Void) async -> Bool {
            var remaining = seconds
            lastApplyStarted = nil
            while remaining > 1e-9 {
                report(remaining)
                await waitWhilePaused()
                guard isCurrent() else { return false }
                let tick = min(remaining, 1)
                await routeDelay(tick)
                guard isCurrent() else { return false }
                remaining -= tick
            }
            return true
        }

        /// Applies one point. An arrival moves the stop index when its receipt is
        /// acknowledged (in `commitAcknowledgedReceipt`, so a late receipt counts too).
        func apply(_ coordinate: LocationCoordinate, arrivalAt arrivalLeg: StopTravelLeg?) async -> Bool {
            await waitWhilePaused()
            guard isCurrent() else { return false }
            // One point per update interval, counted from when the previous step began,
            // so the device round trip does not slow the shown travel speed.
            if let lastApplyStarted {
                let remaining = pace.interval - Date().timeIntervalSince(lastApplyStarted)
                if remaining > 0 { await routeDelay(remaining) }
                await waitWhilePaused()
                guard isCurrent() else { return false }
            }
            lastApplyStarted = Date()
            let arrival = arrivalLeg.map {
                StopArrival(
                    cursor: $0.cursorAfter, routeSnapshot: run.routeSnapshot,
                    progressEpoch: run.progressEpoch,
                    stopIndex: $0.stopIndex, totalStops: run.stops.count
                )
            }
            guard await applyPlannedLocation(
                coordinate, mode: run.mode, stopArrival: arrival,
                trailEpoch: run.settings.arrival == .travel ? run.progressEpoch : nil
            ) != nil else {
                if isCurrent() { stopAfterFailure() }
                return false
            }
            guard isCurrent() else { return false }
            if !engaged {
                locationSessionCoordinator.beginMovement(movementMode)
                if isPaused { locationSessionCoordinator.pauseMovement() }
                engaged = true
            }
            if tracksRouteProgress {
                lapAcknowledged += 1
                route.acknowledgeWaypoint(at: lapAcknowledged - 1, totalCount: max(lapTotal, lapAcknowledged))
            }
            // Something else moved the stop index: the run no longer knows where it is.
            if let arrivalLeg, stopCursor(for: run.mode) != arrivalLeg.cursorAfter {
                endStopRun("the stop index moved")
                return false
            }
            return true
        }

        if tracksRouteProgress { beginLap(at: firstLeg, restart: false) }
        var leg: StopTravelLeg? = firstLeg
        while let current = leg {
            guard isCurrent() else { return }
            let following = StopTravelPlanner.leg(after: current, stops: run.stops, settings: run.settings)

            // The leg's road path, fetched now (never every leg up front).
            var path: LegPath?
            if StopTravelPlanner.needsPath(current, settings: run.settings), let from = current.from {
                publish(.findingRoute, next: current.stopIndex, legSecondsLeft: nil, path: nil)
                if let provider {
                    path = await provider(from, current.to, pace.speed)
                    guard isCurrent() else { return }
                } else {
                    path = .straight(from: from, to: current.to)
                }
            }

            let steps: [StopTravelStep]
            switch StopTravelPlanner.steps(
                for: current, path: path, settings: run.settings,
                metersPerSecond: pace.metersPerSecond, updateHz: pace.updateHz
            ) {
            case .success(let planned):
                steps = planned
            case .failure(let error):
                lastError = error.message
                statusMessage = error.message
                endStopRun("leg to stop \(current.stopIndex + 1) refused: \(error.message)")
                return
            }
            Logger.info(Self.legStartLogLine(current, steps: steps, path: path, run: run, pace: pace), category: .session)

            for step in steps {
                switch step {
                case .travel(let points, _):
                    if tracksRouteProgress {
                        lapTotal += points.count - StopTravelPlanner.estimatedPointCount(
                            for: current, settings: run.settings,
                            metersPerSecond: pace.metersPerSecond, updateHz: pace.updateHz
                        )
                    }
                    for (index, point) in points.enumerated() {
                        publish(
                            .travelling,
                            next: current.stopIndex,
                            legSecondsLeft: Double(points.count - index) * pace.interval,
                            total: Double(points.count) * pace.interval,
                            path: path
                        )
                        guard await apply(point, arrivalAt: index == points.count - 1 ? current : nil) else { return }
                    }
                case .jump(let destination, _, let waitBefore):
                    if waitBefore > 0 {
                        let waited = await countdown(waitBefore) { left in
                            publish(.waitingToJump, next: current.stopIndex, legSecondsLeft: left, total: waitBefore, path: path)
                        }
                        guard waited else { return }
                    }
                    publish(.jumping, next: current.stopIndex, legSecondsLeft: 0, path: path)
                    guard await apply(destination, arrivalAt: current) else { return }
                case .hold(let stop, let seconds):
                    let held = await countdown(seconds) { left in
                        publish(
                            .holding,
                            next: following?.stopIndex ?? stop,
                            legSecondsLeft: nil,
                            holdSecondsLeft: left,
                            heldStop: stop,
                            total: seconds,
                            path: nil
                        )
                    }
                    guard held else { return }
                }
            }

            if tracksRouteProgress {
                lapLegsLeft -= 1
                if lapLegsLeft <= 0, let following { beginLap(at: following, restart: true) }
            }
            leg = following
        }

        // The Move is done; the last stop it reached holds.
        guard isCurrent() else { return }
        if engaged { locationSessionCoordinator.completeMovement() }
        let reachedCursor = stopCursor(for: run.mode)
        if tracksRouteProgress {
            isSimulating = false
            route.completeAcknowledgedPlayback()
            statusMessage = run.settings.progression == .onePerMove
                ? "Holding stop \(min(firstLeg.stopIndex + 1, run.stops.count)) of \(run.stops.count)"
                : "Route playback complete"
        } else if StopTravelPlanner.isFinished(reachedCursor, stopCount: run.stops.count) {
            statusMessage = L10n.text("status.jumpsDone", "All jumps done; holding the last stop")
        }
        Logger.info(StopRunLog.ended("completed; holding the last stop"), category: .session)
        stopRun = nil
        stopProgress = nil
    }

    /// `[StopRun] Leg to stop k of n (...)` for a leg about to start: its distance on the
    /// path it follows and its time (the travelled points, or a realistic jump's wait).
    private static func legStartLogLine(
        _ leg: StopTravelLeg,
        steps: [StopTravelStep],
        path: LegPath?,
        run: StopRun,
        pace: StopRunPace
    ) -> String {
        guard let from = leg.from else { return StopRunLog.placed(stop: leg.stopIndex, of: run.stops.count) }
        var seconds: TimeInterval = 0
        for step in steps {
            switch step {
            case .travel(let points, _): seconds += Double(points.count) * pace.interval
            case .jump(_, _, let waitBefore): seconds += waitBefore
            case .hold: break
            }
        }
        let distance = Geo.totalDistance(
            of: StopTravelPlanner.anchoredPoints(of: path ?? .straight(from: from, to: leg.to), from: from, to: leg.to)
        )
        return StopRunLog.legStart(
            stop: leg.stopIndex, of: run.stops.count, arrival: run.settings.arrival,
            path: path, distanceMeters: distance, seconds: seconds
        )
    }

    /// Ends the running stop run and holds the last applied point.
    private func endStopRun(_ reason: String) {
        guard stopRun != nil else { return }
        Logger.info(StopRunLog.ended("\(reason); holding the last applied point"), category: .session)
        // Cleared first so the engine's own "movement stopped" line does not repeat it.
        stopRun = nil
        simulationTask?.cancel()
        simulationTask = nil
        routePlaybackID = nil
        stopProgress = nil
        isPaused = false
        // Completed only if a stop was actually reached (nothing moved otherwise).
        switch locationSessionCoordinator.state.movement {
        case .moving, .paused:
            locationSessionCoordinator.completeMovement()
        case .idle, .completed:
            break
        }
        if route.playbackState.isActive { route.pausePlayback() }
    }

    /// Waits while paused, without polling; Resume, Stop, Clear or cancellation lets it go.
    private func waitWhilePaused() async {
        while isPaused, !Task.isCancelled {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || !isPaused {
                        continuation.resume()
                    } else {
                        pauseWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.pauseWaiters.removeValue(forKey: id)?.resume()
                }
            }
        }
    }

    private func releasePauseWaiters() {
        let waiters = Array(pauseWaiters.values)
        pauseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func stopCursor(for mode: AppMode) -> StopCursor {
        route.stopCursor(for: mode)
    }

    private func setStopCursor(_ cursor: StopCursor, for mode: AppMode) {
        route.setStopCursor(cursor, for: mode)
    }

    /// Every stop mode starts over at stop 1 (a confirmed Clear; stop edits and Reset
    /// Route reset the shown mode through the route and its observer).
    private func resetStopProgress() {
        route.resetStopProgress()
        stopSequences = [:]
        // Each mode's trail shows how its progress got there; they all go with it.
        travelTrail.reset()
    }

    // MARK: Joystick Mode

    func updateJoystickDirection(_ direction: CGPoint) {
        joystickDirection = direction

        // A location applied earlier (isSimulating) must not stop the stick from
        // engaging; only a running or starting joystick loop does.
        let engaged = hypot(direction.x, direction.y) >= JoystickMovement.deadZone
        guard engaged,
              joystickTask == nil,
              joystickStartTask == nil,
              !isStartingJoystick,
              simulationTask == nil,
              canStartSimulation,
              activeMode == .joystick,
              (targetLocation ?? currentLocation) != nil else {
            return
        }

        let startID = UUID()
        joystickStartID = startID
        requestLocationSearchDismiss()
        joystickStartTask = Task { @MainActor [weak self] in
            await self?.startSimulation()
            if self?.joystickStartID == startID {
                self?.joystickStartTask = nil
                self?.joystickStartID = nil
            }
        }
    }

    private func startJoystick(at start: LocationCoordinate) async {
        // Single flight: the Move button, the stick and the arrow keys can all start it.
        guard !Task.isCancelled, !isStartingJoystick else { return }
        isStartingJoystick = true
        defer { isStartingJoystick = false }
        let engagementID = joystickEngagementID
        let operationGeneration = locationOperationGeneration
        simulationTask?.cancel()
        joystickTask?.cancel()
        simulationTask = nil
        routePlaybackID = nil
        joystickTask = nil
        joystickDeliveryID = nil

        isPaused = false
        isSimulating = false
        await locationBridge.setQueueStrategy(.latestWins)
        // The ended run's last apply finishes first; the checks after it read fresh state.
        guard !Task.isCancelled,
              engagementID == joystickEngagementID,
              await awaitUnwindingEngine(for: .joystick),
              !Task.isCancelled,
              engagementID == joystickEngagementID,
              locationClearTask == nil,
              operationGeneration == locationOperationGeneration else { return }
        let start = targetLocation ?? currentLocation ?? start  // where the ended run left the phone (BL-007)
        guard await applyPlannedLocation(start, mode: .joystick) != nil,
              operationGeneration == locationOperationGeneration,
              engagementID == joystickEngagementID,
              locationClearTask == nil,
              locationSessionCoordinator.state.application.isActive else {
            return
        }
        locationSessionCoordinator.beginMovement(.joystick)

        let deliveryID = UUID()
        joystickDeliveryID = deliveryID
        let interval: TimeInterval = 1.0 / max(updateFrequencyHz, 1)
        joystickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.joystickDeliveryID == deliveryID {
                // Ticks are scheduled against a monotonic deadline, not a full sleep
                // after each round trip: an apply taking 30 ms of a 100 ms interval
                // sleeps only the remaining 70 ms, so the delivered rate stays ~interval
                // regardless of helper latency (the Stop travel loop's pattern).
                let tickBegan = Date()
                func sleepRemainder() async {
                    await self.routeDelay(max(0, interval - Date().timeIntervalSince(tickBegan)))
                }
                guard !self.isPaused else {
                    await sleepRemainder()
                    continue
                }
                var direction = self.joystickDirection
                guard hypot(direction.x, direction.y) >= JoystickMovement.deadZone else {
                    await sleepRemainder()
                    continue
                }
                if self.smoothTurns {
                    direction = self.smoothedDirection(direction)
                }
                guard let acknowledged = self.locationSessionCoordinator.state.lastAcknowledgedReceipt?.coordinate else {
                    await sleepRemainder()
                    continue
                }
                let next = JoystickMovement.nextCoordinate(
                    from: acknowledged,
                    direction: direction,
                    speedMetersPerSecond: self.joystickSpeed,
                    deltaTime: interval
                )
                if next != acknowledged {
                    let receipt = await self.applyPlannedLocation(next, mode: .joystick)
                    if receipt != nil {
                        self.lastJoystickHeadingDegrees = JoystickReadout.degrees(direction)
                    }
                    if receipt == nil,
                       case .ready = self.locationSessionCoordinator.state.connection {
                        await sleepRemainder()
                        continue
                    }
                    guard self.locationSessionCoordinator.state.connection.isReady else { break }
                }
                await sleepRemainder()
            }
            if self.joystickDeliveryID == deliveryID {
                self.joystickTask = nil
                self.joystickDeliveryID = nil
            }
        }
    }

    func disengageJoystick() {
        // Cancel any in-flight start so it never engages later; never clobber another mode's
        // active movement, pending application, or simulation flags (BL-012 / AUDIT-10).
        let isJoystickMoving: Bool
        switch locationSessionCoordinator.state.movement {
        case .moving(.joystick), .paused(.joystick):
            isJoystickMoving = true
        case .idle, .moving, .paused, .completed:
            isJoystickMoving = false
        }
        let hadJoystickActivity = joystickTask != nil || joystickStartTask != nil
            || isStartingJoystick || isJoystickMoving
        joystickEngagementID &+= 1
        joystickStartTask?.cancel()
        joystickStartTask = nil
        joystickStartID = nil
        joystickTask?.cancel()
        joystickTask = nil
        joystickDeliveryID = nil
        simulation.resetJoystick()
        joystickDirection = .zero
        guard hadJoystickActivity else { return }
        if case .applying(let requestID, _) = locationSessionCoordinator.state.application,
           pendingApplications[requestID]?.mode == .joystick {
            _ = locationSessionCoordinator.cancelPendingApplication(requestID: requestID)
            pendingApplications.removeValue(forKey: requestID)
        }
        isSimulating = false
        isPaused = false
        locationSessionCoordinator.completeMovement()
        statusMessage = L10n.text("status.joystickDisengaged", "Joystick disengaged; location held")
    }

    var effectiveMetersPerSecond: Double {
        simulation.effectiveMetersPerSecond
    }

    /// The speed of the movement under way, for the telemetry readouts: Joystick's own
    /// speed while the joystick moves, the travel speed for other movement, else 0.
    var shownMovementSpeedMetersPerSecond: Double {
        let presentation = locationPresentation
        guard presentation.isMovementActive, !presentation.isMovementPaused else { return 0 }
        if case .moving(.joystick) = locationSessionCoordinator.state.movement { return joystickSpeed }
        return effectiveMetersPerSecond
    }

    // These forward to `SimulationSpeed`, which now owns the preset tables. They remain as
    // methods so existing call sites and tests keep working; they will be removed when
    // AppState is decomposed and views read the speed data directly.
    func mockMetersPerSecond(for speed: SimulationSpeed) -> Double {
        speed.presetMetersPerSecond
    }

    // MARK: Speed Control

    func setSpeed(_ speed: SimulationSpeed) {
        simulation.setSpeed(speed)
    }

    func copyCoordinates() {
        let location = targetLocation ?? currentLocation
        let text = location.map { String(format: "%.6f, %.6f", $0.latitude, $0.longitude) } ?? ""
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            copiedFeedback = false
        }
    }

    private func smoothedDirection(_ raw: CGPoint) -> CGPoint {
        simulation.smoothedDirection(raw)
    }

    func submitLocationBridgeEvent(_ event: LocationBridgeEvent) {
        handleLocationBridgeEvent(event)
    }

    private func handleLocationBridgeEvent(_ event: LocationBridgeEvent) {
        switch event {
        case .sessionReady(let identity):
            locationSessionCoordinator.connectionReady(identity)
        case .sessionLost(_, let reason):
            handleLocationSessionLoss(.bridgeTerminated(exitCode: -1), reason: reason)
        case .processTerminated(let exitCode):
            handleLocationSessionLoss(.bridgeTerminated(exitCode: exitCode))
        case .receipt(let receipt):
            guard locationClearTask == nil else { return }
            let result = locationSessionCoordinator.accept(receipt)
            if result == nil {
                commitAcknowledgedReceipt(receipt)
            }
        }
    }

    private func handleLocationSessionLoss(
        _ event: LocationSessionLossEvent,
        reason: String? = nil
    ) {
        // The device may have rebooted (which unmounts the Developer Disk Image):
        // check the mount again before the next injection. Discovery clears the
        // selection before reporting the lost device, so prefer the event's ID.
        let lostDeviceID: String? = {
            if case .selectedDeviceLost(let stableDeviceID) = event { return stableDeviceID }
            return selectedDevice?.id
        }()
        if let ddiPreparer, let lostDeviceID {
            Task { await ddiPreparer.forget(udid: lostDeviceID) }
        }
        simulationTask?.cancel()
        joystickEngagementID &+= 1
        joystickStartTask?.cancel()
        joystickTask?.cancel()
        simulationTask = nil
        routePlaybackID = nil
        joystickStartTask = nil
        joystickStartID = nil
        joystickTask = nil
        joystickDeliveryID = nil
        isSimulating = false
        isPaused = false
        simulation.resetJoystick()
        joystickDirection = .zero

        if case .tunnelStoppedByUser = event {
            // Stop Tunnel (or a transport switch) is the user's: nothing reconnects until
            // an explicit Start, Move, Reconnect tunnel or Reapply location. Reconnect
            // tunnel's own restart is not a Stop: it is the user asking to reconnect.
            if tunnelReconnectTask == nil {
                isAutomaticReconnectLatchedByUser = true
                // The location a replaced helper held ends with the Stop, too, also one a
                // replacement still in flight keeps.
                locationSupersedeGeneration &+= 1
                managedLocationSessionSource.discardInheritedHeldSessions()
            }
            cancelAutomaticReconnect(reason: "Tunnel stopped")
            locationSessionCoordinator.stopMovement()
            locationRecoveryTask?.cancel()
            locationRecoveryTask = nil
            // The location ended only if the helper confirmed it closed the connection
            // the location was held on; otherwise saying "real location" would be false.
            let heldDevice = selectedDevice?.id
            guard let heldDevice,
                  let close = tunnelQuitController.pendingHelperStop(for: heldDevice) else {
                if locationSessionCoordinator.state.lastAcknowledgedReceipt != nil {
                    locationSessionCoordinator.connectionLost(reason: event.reason)
                    statusMessage = Self.tunnelStopCloseNotSentMessage
                }
                return
            }
            let snapshot = captureStopCloseSnapshot(heldDevice: heldDevice)
            stopCloseObservationTask = Task { @MainActor [weak self] in
                let ended = await close.value
                guard let self, self.isStopCloseStillCurrent(snapshot) else { return }
                if ended {
                    self.locationSessionCoordinator.locationEndedByStop()
                    self.simulation.currentLocation = nil
                    self.statusMessage = AppState.tunnelStoppedByClosingMessage
                } else {
                    self.locationSessionCoordinator.connectionLost(
                        reason: "Tunnel stopped, but the device connection did not confirm it closed"
                    )
                    self.statusMessage = self.tunnelQuitController.stopDisconnectOutcome
                        .flatMap(AppState.tunnelStopUnconfirmedMessage) ?? AppState.tunnelStopCloseSentMessage
                }
            }
            return
        } else if let reason {
            locationSessionCoordinator.connectionLost(reason: reason)
        } else {
            locationSessionCoordinator.submit(event)
        }

        guard event.startsAutomaticRecovery else {
            locationRecoveryTask?.cancel()
            locationRecoveryTask = nil
            cancelAutomaticReconnect(reason: event.reason)
            return
        }
        if automaticRecoveryEnabled {
            startLocationRecovery(establishSession: establishRecoverySession)
        }
        // No burst could start now (or a burst is not allowed here): wait for the phone.
        // A burst that did start arms the wait itself if it is exhausted.
        if locationRecoveryTask == nil {
            armAutomaticReconnectIfEligible(afterFailedBurst: false)
        }
    }

    /// Rebuilds the lost session over a verified transport (the burst then reapplies).
    private var establishRecoverySession: @MainActor (Int, LocationSessionIdentity?) async throws -> LocationSessionIdentity {
        { [weak self] attempt, previous in
            guard let self, let previous else {
                throw LocationSessionTransitionError.noReadySession
            }
            return try await self.device.establishRecoverySession(previous: previous, attempt: attempt)
        }
    }

    func startLocationRecovery(
        strategy: ReconnectionStrategy? = nil,
        establishSession: @escaping @MainActor (Int, LocationSessionIdentity?) async throws -> LocationSessionIdentity
    ) {
        // Recovery reapplies a location the device held. A point staged after a Clear (or
        // only selected) has no receipt: it is sent by Move, never automatically
        // (PRODUCT_REQUIREMENTS 5.2).
        guard canBeginLocationOperation,
              locationSessionCoordinator.state.desiredLocation != nil,
              locationSessionCoordinator.state.lastAcknowledgedReceipt != nil,
              locationRecoveryTask == nil else { return }
        // GUI finding 2: Stop's latch holds - nothing reapplies the location until an explicit Start.
        guard !moveBlockedByStopLatch else {
            Logger.info("[Recovery] Not started: Stop latch active", category: .session)
            return
        }
        guard !ManagedRuntimeChangeGate.isChanging else {
            Logger.info("[Recovery] Deferred: managed runtime change in progress", category: .session)
            return
        }
        lastLocationRecoveryResult = nil
        let strategy = strategy ?? ReconnectionStrategy.default
        // The same Developer Disk Image gate as every Move (`applyPlannedLocation`): a
        // phone that rebooted while away has none mounted, and the reapply would then be
        // acknowledged while the phone stays on its real location.
        let prepareSession: (@MainActor (LocationSessionIdentity) async throws -> Void)?
        if let preparer = ddiPreparer {
            prepareSession = { candidate in
                do {
                    try await preparer.ensureMounted(udid: candidate.stableDeviceID)
                } catch {
                    Logger.error(
                        "[Recovery] DDI mount failed: " + LogRedaction.redactingDeviceIdentifiers("\(error)"),
                        category: .device
                    )
                    throw error
                }
            }
        } else {
            prepareSession = nil
        }
        locationRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.locationSessionCoordinator.recover(
                strategy: strategy,
                establishSession: establishSession,
                prepareSession: prepareSession
            )
            self.locationRecoveryTask = nil
            self.lastLocationRecoveryResult = result
            self.reportLocationRecoveryResult(result)
        }
    }

    /// Words for the user instead of the enum ("recoveryExhausted" was shown before).
    /// An exhausted burst after a loss the user did not cause keeps waiting for the phone.
    private func reportLocationRecoveryResult(_ result: LocationSessionTransitionError?) {
        guard let result, result != .recoveryCancelled else { return }
        Logger.info("[Recovery] Burst ended: \(result)", category: .session)
        if result == .transportCloseUnconfirmed {
            // P0-3: nothing reconnects on its own next to a connection that may still hold
            // the location. Clear or Reapply location is the user's explicit next step.
            cancelAutomaticReconnect(reason: "previous connection close unconfirmed")
            lastError = Self.transportCloseUnconfirmedText
            return
        }
        if result == .runtimeChanging {
            armAutomaticReconnectIfEligible(afterFailedBurst: false)
            statusMessage = isAwaitingAutomaticReconnect
                ? Self.automaticReconnectWaitingText : ManagedRuntimeChangeGate.refusalMessage
            return
        }
        if result == .recoveryExhausted {
            armAutomaticReconnectIfEligible(afterFailedBurst: true)
        }
        if isAwaitingAutomaticReconnect {
            statusMessage = Self.automaticReconnectWaitingText
        } else {
            lastError = "Couldn't reconnect to the phone. Make sure it is unlocked and on this Wi‑Fi or connected by USB, then press Reapply location."
        }
    }

    // MARK: Automatic reconnect (PRODUCT_REQUIREMENTS §7.3)

    /// P0-4: the phone acknowledged the Clear, but the helper could not confirm it.
    static let clearUnconfirmedText = NSLocalizedString(
        "clear.acknowledgedUnconfirmed.status", comment: "The phone acknowledged Clear but PathChanger could not confirm it")

    /// P0-4: the words after automatic recovery stopped, naming the limit it hit.
    static func automaticReconnectExhaustedText(_ limit: AutoReconnectBudget.Limit) -> String {
        switch limit {
        case .bursts:
            return NSLocalizedString("autoReconnect.exhausted.bursts",
                                     comment: "Automatic recovery stopped after its burst limit")
        case .duration:
            return NSLocalizedString("autoReconnect.exhausted.duration",
                                     comment: "Automatic recovery stopped after its time limit")
        }
    }

    /// PathChanger is reopening the tunnel itself after a loss the user did not cause.
    var isTunnelAutoReconnecting: Bool {
        tunnelAutoReconnector.isReconnecting
    }

    /// The last automatic tunnel attempt's failure while reconnecting, for the notice.
    var tunnelReconnectLastAttemptError: String? {
        tunnelAutoReconnector.lastAttemptError
    }

    /// A Start replaced a stalled helper connection, which ended a location held on it.
    /// While a recovery burst owns the session it is not a new loss (review 2026-11-03
    /// issue 6): the burst is already reconnecting and reapplies over the replacing
    /// connection, and reporting it dropped the burst's pending request, so a reapply the
    /// phone applied was rejected. A burst that already ended has cleared its task first,
    /// so a replacement after its reapply is still reported.
    func helperConnectionReplaced(deviceId: String) {
        guard selectedDevice?.id == deviceId,
              locationSessionCoordinator.state.lastAcknowledgedReceipt != nil else { return }
        guard locationRecoveryTask == nil else {
            Logger.info("[Recovery] The helper connection was replaced during a recovery burst; the burst reapplies over it", category: .session)
            return
        }
        handleLocationSessionLoss(.endpointReplaced)
    }

    /// Stop on the tunnel pill or in Settings while the tunnel reconnects by itself
    /// (review 2026-11-03 issue 1): Stop Tunnel, which latches the tunnel reconnect, and the
    /// same hold on the location reconnect a Stop of a live tunnel sets, whose burst would
    /// otherwise reopen the helper connection behind the Stop. Start, Move or Reconnect
    /// tunnel lifts both; Reapply location lifts only the location hold.
    /// G5 H6/D5: Retry Disconnect from the pill - one bounded attempt that never clears Stop's latch.
    /// A confirmed close of the held device's connection ends the location; anything else keeps it.
    func retryStopDisconnect() async {
        let heldDevice = selectedDevice?.id
        let snapshot = captureStopCloseSnapshot(heldDevice: heldDevice)
        guard let outcome = await tunnelQuitController.retryStopDisconnectForHeldLocation(),
              isStopCloseStillCurrent(snapshot) else { return }
        switch outcome {
        case .nothingHeld:
            break
        case .confirmed(let ids) where heldDevice.map(ids.contains) ?? true:
            break
        default:
            Logger.info("[TunnelStop] Retry Disconnect did not confirm the close: \(outcome)", category: .device)
            statusMessage = Self.tunnelStopUnconfirmedMessage(outcome) ?? statusMessage
            return
        }
        locationSessionCoordinator.locationEndedByStop()
        simulation.currentLocation = nil
        statusMessage = AppState.tunnelStoppedByClosingMessage
    }

    func stopTunnelReconnect() {
        Logger.info("[TunnelReconnect] Stop pressed while reconnecting", category: .device)
        isAutomaticReconnectLatchedByUser = true
        locationSupersedeGeneration &+= 1
        managedLocationSessionSource.discardInheritedHeldSessions()
        cancelAutomaticReconnect(reason: "Stop pressed while the tunnel reconnected")
        locationRecoveryTask?.cancel()
        locationRecoveryTask = nil
        tunnelAutoReconnect.tunnel.stopTunnel()
        statusMessage = L10n.text("status.stoppedReconnecting", "Stopped reconnecting. Press Start to connect again.")
    }

    /// The user selected another phone while the tunnel reconnects to the lost one: stop
    /// that reconnect instead of reopening a phone nobody selected (review 2026-11-03
    /// issue 9). Only a UDID is compared: an endpoint alias may be the same phone.
    private func stopTunnelReconnectIfAnotherPhoneIsSelected(_ selected: Device) {
        guard tunnelAutoReconnector.isReconnecting,
              ArgumentSanitizer.isValidDeviceUDID(selected.id),
              let reconnecting = tunnelAutoReconnect.tunnel.reconnectDeviceId,
              reconnecting != selected.id else { return }
        Logger.info("[TunnelReconnect] Another phone was selected; stopping the reconnect to the lost one", category: .device)
        tunnelAutoReconnect.tunnel.stopTunnel()
        statusMessage = String(format: L10n.text("status.stoppedReconnectingOther", "Stopped reconnecting to the previous iPhone because you selected %@. Press Start to connect to it."), "\(selected.displayName)")
    }

    /// Plain words for the GUI while PathChanger waits for (or is reconnecting to) the phone,
    /// and once the tunnel reconnect ran out of budget (AUDIT-11).
    var automaticReconnectNotice: String? {
        let tunnelText = tunnelAutoReconnector.exhaustedLimit.map(TunnelAutoReconnectPolicy.exhaustedText)
        guard let location = locationReconnectNotice else { return tunnelText }
        return tunnelText.map { "\($0)\n\(location)" } ?? location
    }

    private var locationReconnectNotice: String? {
        if let limit = automaticReconnectExhaustion { return Self.automaticReconnectExhaustedText(limit) }
        guard isAwaitingAutomaticReconnect else { return nil }
        // P0-3: an explicit Reapply may restart the wait after an unconfirmed close; the
        // old connection may still hold the location, so say so (owner, 2026-11-29).
        if locationSessionCoordinator.previousConnectionMayHoldLocation {
            return Self.automaticReconnectOldConnectionText
        }
        let state = locationSessionCoordinator.state
        if case .reconnecting = state.connection { return Self.automaticReconnectingText }
        if case .applying = state.application { return Self.automaticReconnectingText }
        return Self.automaticReconnectWaitingText
    }

    /// P0-4: the one place an explicit Start, Reconnect tunnel, Reapply location or Move
    /// lifts a Stop's or Clear's hold on automatic reconnect; it also starts a new
    /// automatic-recovery budget and ends an exhausted one, the tunnel reconnect's too.
    private func liftAutomaticReconnectHoldByUser() {
        isAutomaticReconnectLatchedByUser = false
        automaticReconnectBudget = nil
        automaticReconnectExhaustion = nil
        tunnelAutoReconnector.resetBudgetForUserAction()
    }

    private func automaticReconnectDecision() -> AutoReconnectPolicy.Decision {
        let state = locationSessionCoordinator.state
        return AutoReconnectPolicy.evaluate(AutoReconnectPolicy.Inputs(
            isEnabled: automaticReconnect.isEnabled,
            isLatchedByUser: isAutomaticReconnectLatchedByUser,
            hasClearPending: !canBeginLocationOperation,
            application: state.application,
            hasAcknowledgedReceipt: state.lastAcknowledgedReceipt != nil,
            awaitedDeviceID: locationSessionCoordinator.recoverableDeviceID,
            selectedDeviceID: selectedDevice?.id
        ))
    }

    /// Start waiting for the lost phone, when the policy allows it. Idempotent.
    private func armAutomaticReconnectIfEligible(afterFailedBurst: Bool) {
        guard automaticReconnectTask == nil else { return }
        let decision = automaticReconnectDecision()
        guard case .wait(let deviceID) = decision else {
            Logger.debug("[AutoReconnect] Not waiting: \(decision)", category: .session)
            return
        }
        // P0-4: recovery that reached its limit stays stopped until an explicit action.
        if let limit = automaticReconnectExhaustion {
            Logger.debug("[AutoReconnect] Not waiting: recovery stopped at its \(limit) limit", category: .session)
            return
        }
        // A budget runs from the loss until the location is applied again: a newer
        // receipt than the one the budget began with is a new episode.
        let heldReceiptID = locationSessionCoordinator.state.lastAcknowledgedReceipt?.requestID
        if automaticReconnectBudget?.heldReceiptID != heldReceiptID || automaticReconnectBudget == nil {
            var budget = AutoReconnectBudget(startedAt: automaticReconnect.now(), heldReceiptID: heldReceiptID)
            // The burst that just failed (the loss's own, or a Reapply's) counts.
            if afterFailedBurst { budget.recordBurst() }
            automaticReconnectBudget = budget
        }
        automaticReconnectID &+= 1
        let id = automaticReconnectID
        isAwaitingAutomaticReconnect = true
        // A loss pauses a moving run, but every engine was cancelled: while waiting no
        // movement runs (the location holds), so Movement is not left Paused (§4.4).
        switch locationSessionCoordinator.state.movement {
        case .moving, .paused:
            locationSessionCoordinator.stopMovement()
        case .idle, .completed:
            break
        }
        device.awaitedReconnectDeviceID = deviceID
        automaticReconnectWaiter.discardPendingSignal()
        locationAdvertHints.reset()
        if isAwaitedDeviceVisible(deviceID) {
            automaticReconnectWaiter.signalReachable()
        }
        statusMessage = Self.automaticReconnectWaitingText
        Logger.info(
            "[AutoReconnect] Waiting for " + LogRedaction.redactingDeviceIdentifiers(deviceID)
                + " to come back" + (afterFailedBurst ? " after an exhausted burst" : ""),
            category: .session
        )
        let lastBurstEnded = afterFailedBurst ? automaticReconnect.now() : nil
        automaticReconnectTask = Task { @MainActor [weak self] in
            await self?.runAutomaticReconnect(
                id: id,
                deviceID: deviceID,
                failedBursts: afterFailedBurst ? 1 : 0,
                lastBurstEnded: lastBurstEnded
            )
        }
    }

    /// The device tunnel is live again: a wait for the phone runs its burst now, also
    /// during the spacing after a failed burst (live 2026-11-03: the tunnel was back at
    /// 04:00:30 and the location only at 04:00:42).
    private func tunnelBecameLive() {
        // A Clear or Stop the user pressed holds automatic reapplies back, this one too.
        // Only looked at here: it is taken once the restore's guards pass (review
        // 2026-11-03 issue 3: a refused restore used to drop it without a word).
        if let device = selectedDevice, !ownsLocationOperation, !isAutomaticReconnectLatchedByUser,
           managedLocationSessionSource.inheritedHeldSession(for: device.id) != nil {
            Task { @MainActor [weak self] in
                await self?.reapplyInheritedHeldLocation(for: device)
            }
            return
        }
        guard automaticReconnectTask != nil else { return }
        Logger.info("[AutoReconnect] The tunnel is live again; reapplying the held location now", category: .session)
        automaticReconnectWaiter.signalTunnelLive()
    }

    /// The tunnel came back through a new location helper that replaced an earlier
    /// PathChanger's (live 2026-11-03: orphaned helpers lost the local network). The held
    /// location the old helper listed is restored as held, then marked lost: stopping that
    /// helper ended it on the phone, and the recovery reapplies it over the live tunnel.
    /// Only while no Clear, Stop or explicit apply ran in this launch: an earlier launch
    /// recorded what that helper lists, so its stamp is `.initial`.
    private func reapplyInheritedHeldLocation(for device: Device) async {
        // The restore's own guards, before taking it: a refusal here keeps it for the
        // next tunnel edge (another phone selected, or a Move or Stop since the edge).
        guard selectedDevice?.id == device.id, !ownsLocationOperation, !isAutomaticReconnectLatchedByUser,
              let peeked = managedLocationSessionSource.inheritedHeldSession(for: device.id) else {
            Logger.info("[AppState] Not restoring the location a replaced helper held yet; keeping it", category: .session)
            return
        }
        let clearEpoch = peeked.clearEpoch ?? locationOperationGeneration
        guard clearEpoch == locationOperationGeneration else {
            Logger.info("[AppState] Not restoring the location a replaced helper held: a Clear came after it", category: .session)
            managedLocationSessionSource.discardInheritedHeldSessions()
            return
        }
        // Any Clear, Stop or explicit apply of this launch superseded it, including one
        // that never reached the helper or ran while the replacement was in flight
        // (review 2026-11-03 reconnect-audit rounds 1-2).
        guard peeked.supersedeGeneration == locationSupersedeGeneration else {
            Logger.info(
                "[AppState] Not restoring the location a replaced helper held: a Clear, Stop or Move came after it",
                category: .session
            )
            managedLocationSessionSource.discardInheritedHeldSessions()
            return
        }
        // No await since the peek: this is the same session. A refusal after the
        // restore's own awaits means a Clear or Move superseded it.
        guard let inherited = managedLocationSessionSource.takeInheritedHeldSession(for: device.id) else { return }
        guard await restoreManagedHelperSession(
            inherited.session,
            helperID: inherited.helperID,
            for: device,
            expectedClearEpoch: clearEpoch
        ) else {
            return
        }
        // A Stop pressed while the restore awaited: hold the location back, as for any
        // automatic reapply (it reads uncertain, nothing is sent).
        guard !isAutomaticReconnectLatchedByUser else {
            locationSessionCoordinator.connectionLost(reason: "The location helper that held it was replaced")
            return
        }
        Logger.info("[AppState] Restored the location a replaced helper held; reapplying it", category: .session)
        handleLocationSessionLoss(.endpointReplaced, reason: "The location helper that held it was replaced")
        if automaticReconnectTask != nil {
            automaticReconnectWaiter.signalTunnelLive()
        }
    }

    /// A launch failed after this app stopped the helper that held the location (another
    /// build's, or an orphan): the phone no longer holds it and no helper runs (review
    /// 2026-11-04 issue 3). The location reads uncertain with the reason, never held: it is
    /// recorded in the coordinator only (nothing is sent), and the inherited session stays
    /// for the next successful start's tunnel edge to reapply, under the same rules as
    /// after a successful replacement.
    private func replacedHelperLocationEnded(_ text: String) {
        statusMessage = text
        guard let device = selectedDevice, !ownsLocationOperation,
              let inherited = managedLocationSessionSource.inheritedHeldSession(for: device.id),
              (inherited.clearEpoch ?? locationOperationGeneration) == locationOperationGeneration,
              inherited.supersedeGeneration == locationSupersedeGeneration,
              let receipt = inherited.session.locationReceipt(helperID: inherited.helperID) else {
            return
        }
        let identity = LocationSessionIdentity(
            stableDeviceID: device.id,
            transport: receipt.transport,
            endpointClass: receipt.endpointClass,
            generation: receipt.sessionGeneration
        )
        guard locationSessionCoordinator.adoptHeldSession(identity: identity, receipt: receipt) == nil else { return }
        locationSessionCoordinator.connectionLost(reason: text)
        simulation.currentLocation = receipt.coordinate
        simulation.targetLocation = receipt.coordinate
    }

    private func isAwaitedDeviceVisible(_ deviceID: String) -> Bool {
        DeviceManager.reconnectVisibleDeviceIDs(
            usb: device.usbDirectDeviceIds, network: device.wifiDirectDeviceIds,
            bonjour: device.networkAdvertisedDeviceIds, mode: deviceManager.connectionMode
        ).contains(deviceID)
    }

    // MARK: RemotePairing advert hint (live 2026-11-03)

    private func updateRemotePairingBrowsing(armed: Bool) {
        guard let browser = remotePairingAdvertBrowser else { return }
        let shouldBrowse = armed && !isRemotePairingBrowsingShutDown
        if !shouldBrowse {
            // Nothing armed: a restart after a failure is moot, and the next reconnect
            // gets its own restarts.
            remotePairingBrowseRestartTask?.cancel()
            remotePairingBrowseRestartTask = nil
            remotePairingBrowseFailures = 0
        }
        guard shouldBrowse != isBrowsingRemotePairingAdverts else { return }
        isBrowsingRemotePairingAdverts = shouldBrowse
        if shouldBrowse {
            browser.start(
                onAdvert: { [weak self] news in self?.remotePairingAdvertAppeared(news) },
                onFailure: { [weak self] in self?.remotePairingBrowseFailed() }
            )
        } else {
            browser.stop()
        }
    }

    /// The browse failed and ended itself (review 2026-11-03 issue 10). While a reconnect
    /// is still armed, browse again after `RemotePairingBrowseRestart.delay`, at most
    /// `maximumRestarts` times per reconnect; the reconnect timers run regardless.
    private func remotePairingBrowseFailed() {
        guard isBrowsingRemotePairingAdverts else { return }
        isBrowsingRemotePairingAdverts = false
        remotePairingBrowseFailures += 1
        guard remotePairingBrowseFailures <= RemotePairingBrowseRestart.maximumRestarts else {
            Logger.info(
                "[RemotePairingBrowse] Not browsing again for this reconnect after "
                    + "\(remotePairingBrowseFailures) failures; the reconnect timers still run",
                category: .device
            )
            return
        }
        let sleeper = remotePairingBrowseRestartSleeper
        remotePairingBrowseRestartTask?.cancel()
        remotePairingBrowseRestartTask = Task { @MainActor [weak self] in
            do {
                try await sleeper.sleep(seconds: RemotePairingBrowseRestart.delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.remotePairingBrowseRestartTask = nil
            self.updateRemotePairingBrowsing(
                armed: self.tunnelAutoReconnector.isReconnecting || self.isAwaitingAutomaticReconnect
            )
        }
    }

    /// The phone may be back: both reconnects look again now instead of on their timers.
    /// Their own spacing bounds the attempts, and each takes at most one advert per
    /// `RemotePairingAdvertHintLimiter.window` (any Apple device on the LAN advertises).
    /// The device list and its reachability words are untouched: an opaque advert is not
    /// the phone.
    private func remotePairingAdvertAppeared(_ news: RemotePairingAdvertNews) {
        // A callback already queued when browsing stopped.
        guard isBrowsingRemotePairingAdverts else { return }
        Logger.info(
            news.isReplacement
                ? "[RemotePairingBrowse] A RemotePairing advert replaced a withdrawn one; the phone may be back"
                : "[RemotePairingBrowse] A RemotePairing advert appeared; the phone may be back",
            category: .device
        )
        tunnelAutoReconnector.noteRemotePairingAdvert(news)
        if automaticReconnectTask != nil, locationAdvertHints.admit(at: automaticReconnect.now(), news: news) {
            automaticReconnectWaiter.signalRemotePairingAdvert()
        }
    }

    private func shutDownRemotePairingBrowsing() {
        isRemotePairingBrowsingShutDown = true
        updateRemotePairingBrowsing(armed: false)
    }

    /// Wait for the phone (or the fallback timer), respect the spacing, run one burst;
    /// repeat with backoff until the reapply is acknowledged or the wait is cancelled.
    private func runAutomaticReconnect(
        id: UInt64,
        deviceID: String,
        failedBursts initialFailures: Int,
        lastBurstEnded initialBurstEnd: Date?
    ) async {
        defer {
            if automaticReconnectID == id { finishAutomaticReconnect() }
        }
        var failedBursts = initialFailures
        var lastBurstEnded = initialBurstEnd
        var skipNextWake = false
        var retriedWithoutRuntimeChange = false
        while !Task.isCancelled {
            if automaticReconnectBudgetExhausted() { return }
            let wake: AutoReconnectWaiter.Wake
            if skipNextWake {
                skipNextWake = false
                wake = .reachable
            } else {
                guard let next = await waitForAutomaticReconnectWake(
                    failedBursts: failedBursts, lastBurstEnded: lastBurstEnded
                ) else { return }
                wake = next
            }
            guard await ManagedRuntimeChangeGate.waitUntilUnchanged(sleeper: automaticReconnect.sleeper, budgetEnded: automaticReconnectBudgetExhausted, cappedToBudget: cappedToAutomaticReconnectBudget) else { return }
            if automaticReconnectBudgetExhausted() { return }
            let decision = automaticReconnectDecision()
            guard case .wait(let current) = decision, current == deviceID else {
                Logger.info(
                    "[AutoReconnect] Stopped waiting: "
                        + LogRedaction.redactingDeviceIdentifiers(String(describing: decision)),
                    category: .session
                )
                // The lost session is another device's now: wait for that one instead.
                if case .wait = decision, automaticReconnectID == id {
                    finishAutomaticReconnect()
                    armAutomaticReconnectIfEligible(afterFailedBurst: false)
                }
                return
            }

            switch await runOneAutomaticReconnectBurst(wake: wake, failedBursts: failedBursts) {
            case .reconnected, .stopped:
                return
            case .deferredByRuntimeChange:
                let canSkip = ManagedRuntimeChangeGate.isChanging || !retriedWithoutRuntimeChange
                retriedWithoutRuntimeChange = !ManagedRuntimeChangeGate.isChanging
                skipNextWake = canSkip
            case .failed:
                retriedWithoutRuntimeChange = false
                automaticReconnectBudget?.recordBurst()
                lastBurstEnded = automaticReconnect.now()
                failedBursts += 1
            }
        }
    }

    /// P0-4: once the budget's limit is reached, automatic recovery stops and says so.
    /// The coordinator is untouched: the last receipt is kept and the location stays
    /// uncertain (the phone may still show it); nothing reads ended or Ready.
    private func automaticReconnectBudgetExhausted() -> Bool {
        guard let budget = automaticReconnectBudget,
              let limit = budget.exhaustedLimit(now: automaticReconnect.now()) else { return false }
        automaticReconnectBudget = nil
        automaticReconnectExhaustion = limit
        let text = Self.automaticReconnectExhaustedText(limit)
        lastError = text
        statusMessage = text
        Logger.info(
            "[AutoReconnect] Stopped waiting: automatic recovery reached its \(limit) limit after "
                + "\(budget.bursts) bursts; the location stays uncertain",
            category: .session
        )
        return true
    }

    /// No wait outlasts the budget: the 30 minutes end even with no wake.
    private func cappedToAutomaticReconnectBudget(_ timeout: TimeInterval) -> TimeInterval {
        guard let budget = automaticReconnectBudget else { return timeout }
        return min(timeout, budget.remainingTime(now: automaticReconnect.now()))
    }

    private func finishAutomaticReconnect() {
        automaticReconnectTask = nil
        isAwaitingAutomaticReconnect = false
        device.awaitedReconnectDeviceID = nil
        automaticReconnectWaiter.discardPendingSignal()
    }

    /// Stop waiting at once (its in-flight burst is cancelled and unwinds on its own).
    private func cancelAutomaticReconnect(reason: String) {
        guard let task = automaticReconnectTask else { return }
        task.cancel()
        automaticReconnectID &+= 1
        finishAutomaticReconnect()
        Logger.info("[AutoReconnect] Stopped waiting: \(reason)", category: .session)
    }

    /// Stop waiting and wait until its burst (if any) has unwound, so the caller is the
    /// only one driving the location session afterwards.
    func stopAutomaticReconnect(reason: String) async {
        guard let task = automaticReconnectTask else { return }
        cancelAutomaticReconnect(reason: reason)
        await task.value
    }

    /// Quit's own stop: cancels the wait and its burst, but waits for the burst at most
    /// `quitReconnectWaitLimit`. A helper command already sent finishes on its own timeout
    /// (40 s connect, 12 s location); Quit shuts the helper down next anyway.
    static let quitReconnectWaitLimit: TimeInterval = 2

    private func stopAutomaticReconnectForQuit() async {
        // Quit stops the tunnel next; nothing may reopen it meanwhile.
        shutDownRemotePairingBrowsing()
        tunnelAutoReconnector.cancel()
        guard let task = automaticReconnectTask else { return }
        cancelAutomaticReconnect(reason: "Quit")
        let finished = await Self.wait(for: task, atMost: Self.quitReconnectWaitLimit)
        if !finished {
            Logger.info("[AutoReconnect] Quit did not wait for the cancelled burst's helper command", category: .session)
        }
    }

    /// True when `task` ended within `seconds`, false when the time ran out first.
    private static func wait(for task: Task<Void, Never>, atMost seconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            let timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                once.resume(false)
            }
            Task { @MainActor in
                await task.value
                timer.cancel()
                once.resume(true)
            }
        }
    }
}

extension AppState {
    /// Waits for the engine task last ended (Stop, an edit, a mode change) to unwind: its
    /// last apply may still be at the bridge, and a new Move must never overlap it on the
    /// device (AUDIT-04: Teleport and the joystick start used to race it). A cancelled run
    /// returns promptly. False when a Clear, a mode change or another Move came first.
    /// `endingRunningEngine` first ends an engine still running (a one-shot Move's latest
    /// intent wins instead of racing it).
    private func awaitUnwindingEngine(for mode: AppMode, endingRunningEngine: Bool = false) async -> Bool {
        if endingRunningEngine, isMovementEngineRunning { await stopSimulation() }
        guard let unwinding = unwindingEngineTask else { return true }
        let generation = locationOperationGeneration, stopEpoch = stopSimulationEpoch, modeEpoch = simulation.modeChangeEpoch
        isAwaitingEngineUnwind = true
        await unwinding.value
        isAwaitingEngineUnwind = false
        if unwindingEngineTask == unwinding { unwindingEngineTask = nil }
        guard canBeginLocationOperation, activeMode == mode, generation == locationOperationGeneration,
              stopEpoch == stopSimulationEpoch, modeEpoch == simulation.modeChangeEpoch,
              !isMovementEngineRunning, stopRun == nil else {
            Logger.info("[Move] Not started: a Clear, a mode change or another Move came first", category: .session)
            return false
        }
        return true
    }

    private func handleDeviceSelected(_ selected: Device) {
        stopTunnelReconnectIfAnotherPhoneIsSelected(selected)
        if deviceSelectionTask != nil,
           deviceSelectionTarget?.id == selected.id,
           deviceSelectionTarget?.connectionType == selected.connectionType {
            return
        }
        deviceSelectionTask?.cancel()
        let selectionID = UUID()
        deviceSelectionID = selectionID
        deviceSelectionTarget = (selected.id, selected.connectionType)
        deviceSelectionTask = Task { @MainActor [weak self] in
            defer {
                if self?.deviceSelectionID == selectionID {
                    self?.deviceSelectionTask = nil
                    self?.deviceSelectionID = nil
                    self?.deviceSelectionTarget = nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            if await self.restorePublishedManagedLocationSession(for: selected) {
                return
            }
            // The selection may have moved on during the restore probe: only the
            // phone still selected (and uncancelled task) may publish a ready session.
            guard !Task.isCancelled, self.selectedDevice?.id == selected.id else { return }

            let transport: LocationTransport = selected.connectionType == .usb ? .usb : .wifi
            let endpointClass: LocationEndpointClass = .unresolved
            if case .ready(let current) = self.locationSessionCoordinator.state.connection {
                if current.stableDeviceID == selected.id,
                   current.transport == transport {
                    return
                }
                switch self.locationSessionCoordinator.state.application {
                case .applying, .active, .clearing:
                    let reason = current.stableDeviceID == selected.id
                        ? "Device transport changed during an active location operation"
                        : "Selected device changed during an active location operation"
                    self.locationSessionCoordinator.connectionLost(reason: reason)
                    return
                case .idle, .uncertain, .lost, .failed:
                    break
                }
            }

            let generation: UInt64
            if case .ready(let current) = self.locationSessionCoordinator.state.connection {
                generation = current.generation &+ 1
            } else {
                generation = (self.locationSessionCoordinator.state.lastAcknowledgedReceipt?.sessionGeneration ?? 0) &+ 1
            }
            self.locationSessionCoordinator.connectionReady(LocationSessionIdentity(
                stableDeviceID: selected.id,
                transport: transport,
                endpointClass: endpointClass,
                generation: generation
            ))
        }
    }

    private func captureStopCloseSnapshot(heldDevice: String?) -> StopCloseSnapshot {
        let readySession: LocationSessionIdentity?
        if case .ready(let identity) = locationSessionCoordinator.state.connection {
            readySession = identity
        } else {
            readySession = nil
        }
        return StopCloseSnapshot(
            operationGeneration: locationOperationGeneration,
            supersedeGeneration: locationSupersedeGeneration,
            selectedDeviceID: heldDevice,
            readySession: readySession
        )
    }

    private func isStopCloseStillCurrent(_ snapshot: StopCloseSnapshot) -> Bool {
        let readySession: LocationSessionIdentity?
        if case .ready(let identity) = locationSessionCoordinator.state.connection {
            readySession = identity
        } else {
            readySession = nil
        }
        return snapshot.isStillCurrent(
            operationGeneration: locationOperationGeneration,
            supersedeGeneration: locationSupersedeGeneration,
            selectedDeviceID: selectedDevice?.id,
            readySession: readySession
        )
    }
}

/// Resumes a continuation with the first value only.
@MainActor
private final class ResumeOnce {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

extension AppState {
    /// Why `canStartSimulation` refused a Move, for the log.
    private var moveNotStartedReason: String {
        switch moveBlockedByClear {
        case .clearInProgress: return "a Clear is in progress"
        case .clearUnresolved: return "the last Clear is unconfirmed"
        case nil: return "the selected device is not ready"
        }
    }

    private enum AutomaticReconnectBurstOutcome { case reconnected, failed, deferredByRuntimeChange, stopped }

    private func waitForAutomaticReconnectWake(failedBursts: Int, lastBurstEnded: Date?) async -> AutoReconnectWaiter.Wake? {
        let timeout = cappedToAutomaticReconnectBudget(AutoReconnectSchedule.fallbackDelay(afterFailedBursts: failedBursts))
        let wake = await automaticReconnectWaiter.wait(timeout: timeout, sleeper: automaticReconnect.sleeper)
        guard wake != .cancelled, !Task.isCancelled, !automaticReconnectBudgetExhausted() else { return nil }
        if wake != .tunnelLive, let lastBurstEnded {
            let earliest = lastBurstEnded.addingTimeInterval(AutoReconnectSchedule.spacing(afterFailedBursts: failedBursts))
            let remaining = earliest.timeIntervalSince(automaticReconnect.now())
            if remaining > 0 {
                let end = await automaticReconnectWaiter.wait(
                    timeout: cappedToAutomaticReconnectBudget(remaining), sleeper: automaticReconnect.sleeper, endingOn: [.tunnelLive]
                )
                guard end != .cancelled else { return nil }
            }
        }
        return wake
    }

    private func runOneAutomaticReconnectBurst(wake: AutoReconnectWaiter.Wake, failedBursts: Int) async -> AutomaticReconnectBurstOutcome {
        Logger.info("[AutoReconnect] \(wake.logText); reconnecting (burst \(failedBursts + 1))", category: .session)
        automaticReconnectWaiter.discardPendingSignal()
        if locationRecoveryTask == nil {
            startLocationRecovery(strategy: automaticReconnect.burstStrategy, establishSession: establishRecoverySession)
        }
        guard let burst = locationRecoveryTask else {
            if ManagedRuntimeChangeGate.isChanging { return .deferredByRuntimeChange }
            Logger.info("[AutoReconnect] Stopped waiting: no burst could start", category: .session)
            return .stopped
        }
        await withTaskCancellationHandler { await burst.value } onCancel: { burst.cancel() }
        guard !Task.isCancelled else { return .stopped }
        if locationSessionCoordinator.state.application.isActive {
            Logger.info("[AutoReconnect] Reconnected; the held location is applied again", category: .session)
            statusMessage = L10n.text("status.reconnected", "Reconnected — the location is applied again")
            automaticReconnectBudget = nil
            return .reconnected
        }
        return lastLocationRecoveryResult == .runtimeChanging ? .deferredByRuntimeChange : .failed
    }

    var canPauseSimulation: Bool {
        locationPresentation.isMovementActive && !locationPresentation.isMovementPaused
    }

    var isLocationApplicationInFlight: Bool {
        if case .applying = locationSessionCoordinator.state.application { return true }
        return !pendingApplications.isEmpty || !applicationTasks.isEmpty
    }

    func forgetSelectedDevice() {
        guard !isLocationApplicationInFlight, !requiresLocationQuitDecision else { return }
        deviceSelectionTask?.cancel()
        deviceSelectionTask = nil
        deviceSelectionID = nil
        deviceSelectionTarget = nil
        device.forgetSelection()
        locationSessionCoordinator.connectionUnavailable()
    }

    /// Only the background-owning app (or a test opting in) wires global singleton callbacks (BL-021 / AUDIT-18).
    private func wireSharedServiceCallbacksIfRequested(
        _ explicit: Bool,
        effectiveBackgroundServices: Bool,
        ddiDeviceManager: DeviceManager
    ) {
        let wireShared = effectiveBackgroundServices || explicit
        if (managedLocationSessionSource as AnyObject) !== PersistentLocationBridge.shared || wireShared {
            managedLocationSessionSource.onReplacedHelperLocationEnded = { [weak self] text in
                self?.replacedHelperLocationEnded(text)
            }
        }
        guard wireShared else { return }
        PersistentLocationBridge.shared.connectTransportProvider = { [weak ddiDeviceManager] device in
            ddiDeviceManager?.helperConnectTransport(for: device.id)
        }
        TunneldManager.shared.onHelperConnectionReplaced = { [weak self] deviceId in
            self?.helperConnectionReplaced(deviceId: deviceId)
        }
        device.deviceManager.heldConnectionDeviceIdProvider = { TunneldManager.shared.heldConnectionDeviceId }
        TunneldManager.shared.candidateDeviceIDs = { [weak self] in
            guard let self else { return [] }
            return Self.tunnelCandidateDeviceIDs(
                listed: device.availableDevices.map(\.id),
                selected: device.selectedDevice?.id,
                pairingRecords: device.deviceManager.knownPairingRecordDeviceIDs
            )
        }
    }
}
