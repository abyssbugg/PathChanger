//
//  ContentView.swift
//  PathChanger
//
//  Map-first Organic shell from the pctnhc mock.
//

import SwiftUI
import MapKit
import Combine
import AppKit

/// The notice under the tunnel pill. A failed tunnel's error comes first: a reconnect
/// notice shown alone hid why Start failed (review 2026-11-02); with both, both show.
struct TunnelNotice: Equatable {
    let text: String
    let isError: Bool

    static let waitingForDeviceText =
        "Waiting for your iPhone on Wi‑Fi. Unlock it and keep it on this network. Click the tunnel button to cancel."

    static let tunnelReconnectingText =
        "Connection to the iPhone lost. PathChanger keeps trying to reconnect for up to 30 minutes, waiting at most 30 seconds between attempts, until the phone is back or you click the tunnel button to stop. Keep it unlocked and on this Wi‑Fi, or connect the cable."

    static func resolve(
        isWaitingForDevice: Bool,
        isTunnelReconnecting: Bool,
        lastReconnectAttemptError: String? = nil,
        automaticReconnectNotice: String?,
        tunnelError: String?
    ) -> TunnelNotice? {
        // PathChanger reopens the tunnel itself (live 2026-11-03): its own words win over
        // the device wait inside an automatic attempt. The retries can run for 30 minutes, so the last
        // attempt's failure shows under them (review 2026-11-03 issue 2): a refusal that
        // lasts hours is visible, not hidden behind "Reconnecting…".
        if isTunnelReconnecting {
            var lines = [tunnelReconnectingText]
            if let lastReconnectAttemptError { lines.append("Last attempt: \(lastReconnectAttemptError)") }
            if let automaticReconnectNotice { lines.append(automaticReconnectNotice) }
            return TunnelNotice(text: lines.joined(separator: "\n"), isError: lastReconnectAttemptError != nil)
        }
        return resolve(isWaitingForDevice: isWaitingForDevice, automaticReconnectNotice: automaticReconnectNotice,
                       tunnelError: tunnelError)
    }

    static func resolve(
        isWaitingForDevice: Bool,
        automaticReconnectNotice: String?,
        tunnelError: String?
    ) -> TunnelNotice? {
        if isWaitingForDevice {
            return TunnelNotice(text: waitingForDeviceText, isError: false)
        }
        if let tunnelError {
            let text = automaticReconnectNotice.map { "\(tunnelError)\n\($0)" } ?? tunnelError
            return TunnelNotice(text: text, isError: true)
        }
        // After a loss the user did not cause, PathChanger waits for the phone itself.
        return automaticReconnectNotice.map { TunnelNotice(text: $0, isError: false) }
    }
}

/// What a click on the tunnel pill does, and whether it can be clicked. The pill (with
/// Settings) owns the tunnel: Start, Reconnect tunnel, Stop Reconnecting and Stop. The
/// location area never controls it (owner decision 2026-11-03).
enum TunnelPillAction: Equatable {
    case confirmStop
    case stop
    case stopReconnecting
    /// G5 H5: Stop Reconnecting that would end a held location asks first.
    case confirmStopReconnecting
    /// The tunnel failed: reopen it without stopping anything (`AppState.reconnectTunnel`).
    case reconnect
    case start
    case none

    static func resolve(
        isRunning: Bool,
        requiresLocationQuitDecision: Bool,
        isWaitingForDevice: Bool,
        isStarting: Bool,
        isAutoReconnecting: Bool,
        isError: Bool = false
    ) -> TunnelPillAction {
        if isRunning { return requiresLocationQuitDecision ? .confirmStop : .stop }
        // Between attempts (idle or error) and inside one (starting), the click stops the
        // automatic reconnect (review 2026-11-03 issue 1).
        if isAutoReconnecting { return requiresLocationQuitDecision ? .confirmStopReconnecting : .stopReconnecting }
        if isWaitingForDevice { return .stop }
        if isStarting { return .none }
        return isError ? .reconnect : .start
    }

    /// The pill stays clickable while reconnecting even after discovery dropped the lost
    /// phone from the selection: it is the only way to stop the reconnect from the window.
    static func isEnabled(hasSelectedDevice: Bool, isWaitingForDevice: Bool, isAutoReconnecting: Bool,
                          isRunning: Bool = false) -> Bool {
        hasSelectedDevice || isWaitingForDevice || isAutoReconnecting || isRunning
    }
}

/// Whether the location area's Reapply location can run, and the plain reason when it
/// cannot (owner decision 2026-11-03: the location area reapplies over the current
/// connection and never controls the tunnel).
enum LocationReapplyAvailability: Equatable {
    case available
    case unavailable(reason: String)

    static var tunnelNotLiveReason: String { L10n.text("location.reapply.reason.tunnelNotLive", "Connect first: the tunnel is not live") }
    static var nothingHeldReason: String { L10n.text("location.reapply.reason.nothingHeld", "Nothing to reapply: no location is held") }
    static var clearingReason: String { L10n.text("location.reapply.reason.clearing", "Clearing the location: wait for Clear to finish") }
    static var clearUnresolvedReason: String { L10n.text("location.reapply.reason.clearUnresolved", "PathChanger could not confirm the last Clear: press Clear again") }
    static var reapplyingReason: String { L10n.text("location.reapply.reason.reapplying", "Reapplying the location…") }

    static func resolve(
        isReapplying: Bool,
        clearBlock: LocationClearBlock?,
        isTunnelLive: Bool,
        hasHeldLocation: Bool
    ) -> LocationReapplyAvailability {
        if isReapplying { return .unavailable(reason: reapplyingReason) }
        switch clearBlock {
        case .clearInProgress: return .unavailable(reason: clearingReason)
        case .clearUnresolved: return .unavailable(reason: clearUnresolvedReason)
        case nil: break
        }
        // Without a live connection nothing can reach the phone, held location or not.
        guard isTunnelLive else { return .unavailable(reason: tunnelNotLiveReason) }
        guard hasHeldLocation else { return .unavailable(reason: nothingHeldReason) }
        return .available
    }

    /// Offered where the held location may not be on the phone: the connection failed,
    /// or the location is uncertain or lost. A recovery burst (Reconnecting) reapplies by
    /// itself, and a location held over a ready connection needs nothing.
    static func isOffered(connection: LocationConnectionPhase, application: LocationApplicationPhase) -> Bool {
        if case .failed = connection { return true }
        switch application {
        case .uncertain, .lost: return true
        case .idle, .applying, .active, .clearing, .failed: return false
        }
    }

    var isAvailable: Bool { self == .available }

    var disabledReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// What the tunnel pill says. An automatic reconnect reads Reconnecting, never Error
/// (live 2026-11-03).
enum TunnelPillPhase: Equatable {
    case waitingForDevice
    case connecting
    case reconnecting
    case live
    case error
    case stopped

    static func resolve(
        isWaitingForDevice: Bool,
        isStarting: Bool,
        isRunning: Bool,
        isError: Bool,
        isAutoReconnecting: Bool
    ) -> TunnelPillPhase {
        if isRunning { return .live }
        if isAutoReconnecting { return .reconnecting }
        if isWaitingForDevice { return .waitingForDevice }
        if isStarting { return .connecting }
        if isError { return .error }
        return .stopped
    }

    var label: String {
        switch self {
        case .waitingForDevice: return L10n.text("tunnel.pill.waiting", "Waiting for iPhone…")
        case .connecting: return L10n.text("tunnel.pill.connecting", "Connecting…")
        case .reconnecting: return L10n.text("tunnel.pill.reconnecting", "Reconnecting…")
        case .live: return L10n.text("tunnel.pill.live", "Tunnel live")
        // The notice under the pill says what failed; the pill offers the way back.
        case .error: return L10n.text("tunnel.pill.axReconnect", "Reconnect tunnel")
        case .stopped: return L10n.text("tunnel.pill.start", "Start tunnel")
        }
    }
}

/// What the tunnel pill shows: where the tunnel stands (`statusText`) and, apart from it,
/// what a click does (`actionText`, `action`). The title bar builds the model from live
/// state on every render and acts on its `action`, so a location held over the tunnel
/// still asks before Stop (`.confirmStop`).
struct TunnelPillModel: Equatable {
    let phase: TunnelPillPhase
    let action: TunnelPillAction
    let isEnabled: Bool
    let hasSelectedDevice: Bool
    /// G5 H6: Stop's latch holds and its disconnect is not confirmed.
    var stopUnconfirmed = false
    /// G5 H6: Retry Disconnect presses left in this latch, and the budget.
    var retryRemaining = 0
    var retryBudget = 0

    static func resolve(
        isRunning: Bool,
        requiresLocationQuitDecision: Bool,
        isWaitingForDevice: Bool,
        isStarting: Bool,
        isError: Bool,
        isAutoReconnecting: Bool,
        hasSelectedDevice: Bool,
        stopUnconfirmed: Bool = false,
        retryRemaining: Int = 0,
        retryBudget: Int = 0
    ) -> TunnelPillModel {
        TunnelPillModel(
            phase: TunnelPillPhase.resolve(
                isWaitingForDevice: isWaitingForDevice, isStarting: isStarting, isRunning: isRunning,
                isError: isError, isAutoReconnecting: isAutoReconnecting
            ),
            action: TunnelPillAction.resolve(
                isRunning: isRunning, requiresLocationQuitDecision: requiresLocationQuitDecision,
                isWaitingForDevice: isWaitingForDevice,
                isStarting: isStarting, isAutoReconnecting: isAutoReconnecting, isError: isError
            ),
            isEnabled: TunnelPillAction.isEnabled(
                hasSelectedDevice: hasSelectedDevice, isWaitingForDevice: isWaitingForDevice,
                isAutoReconnecting: isAutoReconnecting, isRunning: isRunning
            ),
            hasSelectedDevice: hasSelectedDevice,
            stopUnconfirmed: stopUnconfirmed,
            retryRemaining: retryRemaining,
            retryBudget: retryBudget
        )
    }

    /// G5 H6: whether the pill offers Retry Disconnect, and its words.
    var showsRetryDisconnect: Bool { stopUnconfirmed && phase == .stopped && retryRemaining > 0 }
    var retryDisconnectTitle: String? {
        guard showsRetryDisconnect else { return nil }
        return String(format: NSLocalizedString("tunnel.retryDisconnect.remaining", comment: "Retry Disconnect with the presses left"),
                      retryRemaining, retryBudget)
    }

    var statusText: String {
        switch phase {
        case .waitingForDevice: return L10n.text("tunnel.pill.waiting", "Waiting for iPhone…")
        case .connecting: return L10n.text("tunnel.pill.connecting", "Connecting…")
        case .reconnecting: return L10n.text("tunnel.pill.reconnecting", "Reconnecting…")
        case .live: return L10n.text("tunnel.pill.live", "Tunnel live")
        case .error: return L10n.text("tunnel.pill.failed", "Tunnel failed")
        case .stopped: return stopUnconfirmed ? L10n.text("tunnel.pill.stopUnconfirmed", "Stop requested — disconnection not confirmed.") : L10n.text("tunnel.pill.off", "Tunnel off")
        }
    }

    /// The click's words; nil while a Start runs (the click does nothing then).
    var actionText: String? {
        switch action {
        case .confirmStop, .stop: return phase == .waitingForDevice ? L10n.text("tunnel.pill.cancel", "Cancel") : L10n.text("tunnel.pill.stop", "Stop")
        case .stopReconnecting, .confirmStopReconnecting: return L10n.text("tunnel.pill.stop", "Stop")
        case .reconnect: return L10n.text("tunnel.pill.reconnect", "Reconnect")
        case .start: return L10n.text("tunnel.pill.start", "Start tunnel")
        case .none: return nil
        }
    }

    /// VoiceOver reads the button by what it does, then where the tunnel stands.
    var accessibilityLabel: String {
        switch action {
        case .confirmStop, .stop: return phase == .waitingForDevice ? L10n.text("tunnel.pill.axCancelWaiting", "Cancel waiting for the iPhone") : L10n.text("tunnel.pill.axStop", "Stop tunnel")
        case .stopReconnecting, .confirmStopReconnecting: return L10n.text("tunnel.pill.axStopReconnecting", "Stop reconnecting")
        case .reconnect: return L10n.text("tunnel.pill.axReconnect", "Reconnect tunnel")
        case .start: return L10n.text("tunnel.pill.start", "Start tunnel")
        case .none: return statusText
        }
    }

    var accessibilityValue: String { statusText }

    /// Something is under way: a spinner instead of the status dot.
    var showsProgress: Bool {
        switch phase {
        case .waitingForDevice, .connecting, .reconnecting: return true
        case .live, .error, .stopped: return false
        }
    }

    /// A confirmed stopped tunnel is the one filled call to action; unconfirmed Stop shows status + action (AUDIT-08).
    var isPrimary: Bool { phase == .stopped && !stopUnconfirmed }
}

extension TunnelNotice {
    /// One line of the notice; the reconnect's "Last attempt" line carries its label apart.
    struct Line: Equatable, Hashable {
        let label: String?
        let text: String
    }

    var lines: [Line] {
        text.split(separator: "\n", omittingEmptySubsequences: true).map { raw in
            let line = String(raw)
            let prefix = "Last attempt: "
            if line.hasPrefix(prefix) {
                return Line(label: "Last attempt", text: String(line.dropFirst(prefix.count)))
            }
            return Line(label: nil, text: line)
        }
    }
}

enum AppMode: String, CaseIterable, Identifiable {
    case teleport = "Teleport"
    case jump = "Jump"
    case twospot = "Two-spot"
    case route = "Multi-Spot"
    case joystick = "Joystick"
    case settings = "Settings"

    var id: String { rawValue }

    static var mapModes: [AppMode] { [.teleport, .jump, .twospot, .route, .joystick] }

    var glyph: OrganicGlyph {
        switch self {
        case .teleport: return .teleport
        case .jump: return .jump
        case .twospot: return .twoSpot
        case .route: return .multiSpot
        case .joystick: return .joystick
        case .settings: return .settings
        }
    }

    /// Legacy system-symbol name for views outside the canonical map-first shell.
    var icon: String {
        switch self {
        case .teleport: return "scope"
        case .jump: return "plus.viewfinder"
        case .twospot: return "arrow.left.and.right"
        case .route: return "point.topleft.down.curvedto.point.bottomright.up"
        case .joystick: return "figure.stand"
        case .settings: return "gear"
        }
    }

    var description: String {
        switch self {
        case .teleport: return "One acknowledged hop"
        case .jump: return "Numbered hops, one at a time"
        case .twospot: return "Travel between two points"
        case .route: return "Route through many stops"
        case .joystick: return "Steer by hand"
        case .settings: return "App settings"
        }
    }

    var locationMode: LocationMode? {
        switch self {
        case .teleport: return .teleport
        case .jump: return .jumpTeleport
        case .twospot: return .twoSpot
        case .route: return .multiSpot
        case .joystick: return .joystick
        case .settings: return nil
        }
    }
}

extension AppMode {
    var localizedLabel: String {
        NSLocalizedString(locationAccessibilityIdentifier, comment: "Location mode label")
    }

    var locationAccessibilityIdentifier: String {
        switch self {
        case .teleport: return "location.mode.teleport"
        case .jump: return "location.mode.jump"
        case .twospot: return "location.mode.twoSpot"
        case .route: return "location.mode.multiSpot"
        case .joystick: return "location.mode.joystick"
        case .settings: return "location.mode.settings"
        }
    }
}

/// What the window shows when it first appears. The app always opens in Teleport with the
/// card closed (`.standard`); the offscreen GUI snapshots open other states.
struct ContentViewInitialState: Equatable {
    var mode: AppMode = .teleport
    var cardOpen = false, savedOpen = false
    var showSettings = false

    static let standard = ContentViewInitialState()
}

#if DEBUG
/// Body evaluations of the mounted chrome, for the GUI load benchmark (`GUIUpdateLoadTests`).
enum GUIRenderCounts {
    static var contentView = 0
    static var titleBar = 0
    static var modeCard = 0
    static var statusPanel = 0
}
#endif

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var tunneldManager: TunneldManager
    @StateObject private var searchService = LocationSearchService()
    @ObservedObject private var favorites = LocationFavoritesManager.shared

    @State private var selectedMode: AppMode = .teleport
    @State private var showSettings = false
    @State private var showDeviceMenu = false
    /// The base map style is a preference in `AppPreferences.store` (the scene sets it as the
    /// default AppStorage), shared with the on-map layers menu and the Settings panel.
    @AppStorage(MapLayerConfiguration.baseStyleKey) private var mapStyle: MapStyleType = .standard
    @State private var latitudeInput: String = ""
    @State private var longitudeInput: String = ""
    @State private var addressText: String = "Tap the map"
    @State private var currentError: ErrorHandler.AppError?
    /// The location row's width and the ideal width of each section form (UX-3b `LocationRowPlan`).
    @State private var locationRowWidth: CGFloat = 0
    @State private var locationRowWidths = LocationRowPlan.Widths()
    @FocusState private var searchFocused: Bool
    /// WIN-2 step 5: the collapsed search button has opened the field.
    @State private var searchExpanded = false
    /// The opened field's focus comes from the button's click or key, one run loop later.
    @State private var searchFocusRequested = false
    @State private var searchFocusAttempt = 0
    @State private var searchInternalClickActive = false
    @State private var showErrorDialog = false
    @State private var cardOpen = false
    @State private var savedOpen = false
    @State private var savedTab: SavedTab = .favorites
    @State private var showSearchResults = false
    @AppStorage("PathChanger.Appearance") private var appearanceRaw = OrganicAppearance.light.rawValue
    @AppStorage("dismissedCoach") private var dismissedCoach = false
    @State private var coachOpen = false
    private let initialState: ContentViewInitialState

    init(initialState: ContentViewInitialState = .standard) {
        self.initialState = initialState
        // The map's first appearance sets the active mode from this, so it must start as
        // the initial mode (a run of that mode would otherwise end on appear).
        _selectedMode = State(initialValue: initialState.mode)
        _cardOpen = State(initialValue: initialState.cardOpen)
        _showSettings = State(initialValue: initialState.showSettings)
    }

    var body: some View {
#if DEBUG
        let _ = GUIRenderCounts.contentView += 1
#endif
        ZStack {
            Organic.neutral300.ignoresSafeArea()

            VStack(spacing: 0) {
                OrganicTitleBar(
                    appState: appState,
                    showDeviceMenu: $showDeviceMenu,
                    showSettings: $showSettings,
                    appearanceRaw: $appearanceRaw,
                    onRefresh: {
                        Task {
                            await appState.refreshDevices()
                            await appState.checkTunneldStatus()
                        }
                    }
                )
                .equatable()
                .zIndex(2)

                if let notice = tunnelNotice {
                    TunnelNoticeView(text: notice.text, isError: notice.isError)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(1)
                }

                ZStack(alignment: .topLeading) {
                    SimulationView(
                        mode: selectedMode,
                        mapStyle: $mapStyle,
                        latitudeInput: $latitudeInput,
                        longitudeInput: $longitudeInput,
                        addressText: $addressText,
                        onPickLocation: applyPlace,
                        onOpenLookAround: { cardOpen = false; savedOpen = false; coachOpen = false }
                    )

                    mapChrome
                        .accessibilitySortPriority(1) // UI-008: VoiceOver reads the panel and cards before the map
                }
            }
            .background(Organic.bg).withToasts().disabled(showSettings).accessibilityHidden(showSettings).allowsHitTesting(!showSettings)

            if showSettings {
                OrganicSettingsSheet(isPresented: $showSettings)
                    .zIndex(30)
            }
        }
        .frame(minWidth: WindowLayout.minimumContentSize.width, minHeight: WindowLayout.minimumContentSize.height)
        .installsWindowChrome()
        .background(Organic.bg)
        .preferredColorScheme(OrganicAppearance.persisted(appearanceRaw).colorScheme)
        .onAppear {
            selectedMode = initialState.mode
            appState.activeMode = initialState.mode
            (cardOpen, savedOpen, showSettings) = (initialState.cardOpen, initialState.savedOpen, initialState.showSettings)
            appState.isSettingsPanelShown = showSettings
            Organic.registerFonts()
            syncCoordFields()
            updateCoach()
        }
        .mirrorsSettingsPanel($showSettings, flag: $appState.isSettingsPanelShown)
        .onChange(of: showSettings) { _, isShown in if isShown { searchFocused = false; searchExpanded = false; searchFocusRequested = false; showSearchResults = false; searchInternalClickActive = false; searchFocusAttempt &+= 1 } }
        .onChange(of: searchExpanded) { _, isOpen in showSearchResults = isOpen && !searchService.searchText.isEmpty }
        .onChange(of: appState.locationSearchDismissRequest) { _, _ in dismissSearch(clearQuery: true) }
        .onDisappear { appState.isSettingsPanelShown = false }
        .onChange(of: selectedMode) { oldMode, newMode in
            if newMode != .settings {
                appState.activeMode = newMode
            }
            guard oldMode != newMode else { return }
            // Each mode keeps its own stops: `activeMode` shows the new mode's and keeps
            // every stop mode's progress (owner rule 2026-11-03). It used to truncate the
            // shared list to the new mode's stop limit and clear it for Joystick, which
            // reset every stop mode.
            cardOpen = true
            savedOpen = false
            coachOpen = false
        }
        .onChange(of: appState.locationPresentation.desiredCoordinate) { _, _ in syncCoordFields() }
        .onChange(of: appState.locationSearchFocusRequest) { _, _ in applySearchFocus(
            SearchFocusPolicy.resolveFocusRequest(showSettings: showSettings, isSettingsPanelShown: appState.isSettingsPanelShown,
                                                  isSearchCollapsed: locationRowPlan.searchCollapsed, isSearchExpanded: searchExpanded)) }
        .onChange(of: locationRowPlan.searchCollapsed) { _, collapsed in applySearchFocus(
            SearchFocusPolicy.resolveLayoutTransition(isSearchCollapsed: collapsed, isSearchExpanded: searchExpanded, isSearchFocused: searchFocused,
                                                      searchFocusRequested: searchFocusRequested, isSettingsOpen: showSettings || appState.isSettingsPanelShown)) }
        .collectsMapOverlayFrames()
        .sheet(isPresented: $appState.showOnboarding) { OnboardingView() }
        .onChange(of: appState.showOnboarding) { _, _ in updateCoach() }
        .sheet(isPresented: $showErrorDialog) {
            if let error = currentError {
                if error.type == .iosVersionUnsupported {
                    IOS18WarningDialogView(
                        deviceVersion: appState.selectedDevice?.iosVersion ?? "18+",
                        onDismiss: { showErrorDialog = false; appState.errorHandler.clearCurrentError() },
                        onLearnMore: { NSWorkspace.shared.open($0) }
                    )
                } else {
                    EnhancedErrorDialogView(
                        error: error,
                        onDismiss: { showErrorDialog = false; appState.errorHandler.clearCurrentError() },
                        onAction: { handleErrorAction($0); showErrorDialog = false },
                        onLearnMore: { NSWorkspace.shared.open($0) }
                    )
                }
            }
        }
        .onReceive(appState.errorHandler.$currentError) { if let error = $0 { currentError = error; showErrorDialog = true } }
    }

    private var searchMonitorEnabled: Bool { !showSettings && !appState.isSettingsPanelShown }

    private var mapChrome: some View {
        let expanded = locationRowPlan.searchCollapsed && searchExpanded
        return ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 6) {
                locationPanel
                if expanded {
                    searchBarPanel
                        .frame(width: min(360, max(LocationPanelMetrics.searchMinWidth, locationRowWidth)))
                        .onAppear { deliverDeferredSearchFocus() }
                }
                if showSearchResults && !searchService.searchResults.isEmpty && (!locationRowPlan.searchCollapsed || searchExpanded) {
                    searchResults
                        .background(SearchClickMonitor(isEnabled: searchMonitorEnabled, onMouseDown: beginSearchInternalClick, onMouseUpAfterDown: endSearchInternalClick))
                }
                Spacer().allowsHitTesting(false)
            }
            .padding(.horizontal, Organic.space4)
            .padding(.top, Organic.space4)
            .zIndex(27)

            if savedOpen {
                SavedPlacesCard(tab: $savedTab, onSelect: applyPlace, onClose: { savedOpen = false })
                    .attachesPanelHandle(handleButton)
                    .padding(.leading, ModeContextCard.placementInsets.leading)
                    .padding(.top, ModeContextCard.placementInsets.top)
                    .zIndex(26)
            } else if cardOpen {
                ModeContextCard(
                    mode: $selectedMode,
                    latitudeInput: $latitudeInput,
                    longitudeInput: $longitudeInput,
                    address: addressText,
                    onClose: { cardOpen = false },
                    onMove: performMove,
                    onCommitCoords: commitTeleport
                )
                .attachesPanelHandle(handleButton)
                .modeCardPlacement()
                .zIndex(25)
            }

            if !cardOpen && !savedOpen {
                VStack {
                    Spacer().allowsHitTesting(false)
                    HStack {
                        handleButton.restingPanelHandlePlacement()
                        Spacer().allowsHitTesting(false)
                    }
                    Spacer().allowsHitTesting(false)
                }
            }

            if coachOpen && !cardOpen && !savedOpen { coachToast }
        }
    }

    /// One row of three separate sections (UX-3b, ux-batch addendum-1): search at the leading edge, the
    /// five modes centred on the window's centre line, then Connection, Location, Movement and the applied
    /// coordinate with Reapply, Clear and Saved & History at the trailing edge. `LocationRowPlan` compacts
    /// the sections only when the row is short, from the ideal widths of copies that are never shown.
    private var locationRowPlan: LocationRowPlan {
        LocationRowPlan.make(rowWidth: locationRowWidth, widths: locationRowWidths, searchFocused: searchFocused)
    }

    private var locationPanel: some View {
        let plan = locationRowPlan
#if DEBUG
        MapOverlayFrames.locationRow = LocationRowRecord(rowWidth: locationRowWidth, widths: locationRowWidths, searchFocused: searchFocused, plan: plan)
#endif
        let expanded = plan.searchCollapsed && searchExpanded
        return ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                Group {
                    if plan.searchCollapsed {
                        CollapsedSearchButton(isExpanded: expanded) {
                            if expanded { dismissSearch() } else { searchFocusRequested = true; searchExpanded = true }
                        }
                        .background(SearchClickMonitor(isEnabled: searchMonitorEnabled,
                                                       onMouseDown: { if expanded { beginSearchInternalClick() } },
                                                       onMouseUpAfterDown: endSearchInternalClick))
                    } else {
                        searchBarPanel
                    }
                }
                .frame(width: plan.searchWidth)
                .accessibilitySortPriority(3)
                Spacer(minLength: 0)
                statusBarPanel(plan.status, records: true)
                    .accessibilitySortPriority(1)
            }
            modeBarPanel(iconOnly: plan.modesIconOnly)
                .offset(x: plan.modesOffset)
                .frame(maxWidth: .infinity)
                .accessibilitySortPriority(2)
        }
        .frame(maxWidth: .infinity)
        .frame(height: LocationPanelMetrics.height)
        .background(locationRowMeasurements)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Location")
        .confirmationDialog(L10n.text("location.clearDialog.title", "Return to real GPS?"), isPresented: $appState.isClearConfirmationShown, titleVisibility: .visible) {
            Button(L10n.text("location.action.clear", "Clear simulated location"), role: .destructive) { Task { await appState.clearLocation() } }
            Button(L10n.text("action.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("location.clearDialog.message", "This is the only action that removes the applied location."))
        }
    }

    /// The row's width and the ideal width of every section form (UX-3b), from copies that are never
    /// shown, never hit-tested and hidden from VoiceOver.
    private var locationRowMeasurements: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.reportsWidth { locationRowWidth = $0 }
            VStack(alignment: .leading, spacing: 0) {
                modePill(iconOnly: false).padding(.horizontal, LocationPanelMetrics.inset).fixedSize()
                    .reportsWidth { locationRowWidths.modesLabelled = $0 }
                modePill(iconOnly: true).padding(.horizontal, LocationPanelMetrics.inset).fixedSize()
                    .reportsWidth { locationRowWidths.modesIconOnly = $0 }
                modePill(iconOnly: true, compact: true).padding(.horizontal, LocationPanelMetrics.inset).fixedSize()
                    .reportsWidth { locationRowWidths.modesCompactIconOnly = $0 }
                ForEach(LocationRowPlan.StatusForm.allCases, id: \.self) { form in
                    statusBarPanel(form, records: false).fixedSize()
                        .reportsWidth { locationRowWidths.status[form.rawValue] = $0 }
                }
            }
            .fixedSize().frame(width: 0, height: 0, alignment: .topLeading).hidden().accessibilityHidden(true)
        }
        .allowsHitTesting(false)
    }

    /// Escape or losing focus closes the opened field (WIN-2 step 5); the typed text stays in the search service.
    private func collapseSearch() { searchExpanded = false }

    private func dismissSearch(clearQuery: Bool = false) {
        if clearQuery { searchService.clearSearch() }
        searchFocusAttempt &+= 1; searchFocusRequested = false; searchInternalClickActive = false; searchFocused = false; showSearchResults = false; collapseSearch()
    }

    private func beginSearchInternalClick() { searchInternalClickActive = true }

    private func endSearchInternalClick() {
        guard searchInternalClickActive else { return }
        searchInternalClickActive = false
        if !searchFocused && !searchFocusRequested { collapseSearch(); showSearchResults = false }
    }

    private func requestSearchFocusFromClick() {
        guard !searchFocused, !showSettings, !appState.isSettingsPanelShown else { return }
        searchFocusAttempt &+= 1; let attempt = searchFocusAttempt; searchFocusRequested = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { if searchFocusAttempt == attempt, !searchFocused { searchFocusRequested = false } }
    }

    private func applySearchFocus(_ action: SearchFocusPolicy.FocusRequestResult) {
        if action.shouldRequestFocus { searchFocusRequested = true }; if action.shouldExpand { searchExpanded = true }
        if action.shouldFocusImmediately { deliverDeferredSearchFocus() }
    }

    private func deliverDeferredSearchFocus() {
        searchFocusAttempt &+= 1; let attempt = searchFocusAttempt
        DispatchQueue.main.async {
            guard searchFocusAttempt == attempt else { return }
            let step = SearchFocusPolicy.resolveDeferredFocusAttempt(showSettings: showSettings, isSettingsPanelShown: appState.isSettingsPanelShown, isSearchFocused: searchFocused)
            if step.shouldClearPendingRequest { searchFocusRequested = false }; if step.shouldCollapseSearch { collapseSearch() }
            if step.shouldFocus { searchFocusRequested = true; searchFocused = true; DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { if searchFocusAttempt == attempt { searchFocusRequested = false } } }
        }
    }

    private var searchBarPanel: some View {
        searchField.padding(LocationPanelMetrics.inset).locationSection("locationBar.search")
            .background(SearchClickMonitor(isEnabled: searchMonitorEnabled, onMouseDown: beginSearchInternalClick, onMouseUpAfterDown: endSearchInternalClick))
    }

    private func modeBarPanel(iconOnly: Bool) -> some View {
        modePill(iconOnly: iconOnly, compact: locationRowPlan.compactIconModes).recordsMapOverlayFrame("modeGroup").padding(.horizontal, LocationPanelMetrics.inset)
            .locationSection("locationBar.modes").recordsMapOverlayFrame(iconOnly ? "locationModes.iconOnly" : "locationModes.labelled")
    }

    /// The status section in one of its forms; `records` is false for the measuring copies.
    private func statusBarPanel(_ form: LocationRowPlan.StatusForm, records: Bool) -> some View {
        let iconActions = form.usesIconActions
        return HStack(spacing: LocationPanelMetrics.statusSpacing) {
            statusCluster(form: form, records: records)
            if let reapply = reapplyLocationButton(iconOnly: iconActions) {
                reapply
            }
            clearLocationButton(iconOnly: iconActions)
            savedHistoryButton.recordsMapOverlayFrame(records ? "savedHistoryButton" : nil)
        }
        .padding(.leading, LocationPanelMetrics.inset)
        .padding(.trailing, LocationPanelMetrics.inset + 2)
        .locationSection(records ? "locationBar.status" : nil)
        .recordsMapOverlayFrame(records ? "locationStatus.\(form)" : nil)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Organic.neutral600)
                .accessibilityHidden(true)
            TextField(L10n.Accessibility.searchPlaceholder, text: $searchService.searchText)
                .textFieldStyle(.plain)
                .font(Organic.body(12.5, weight: .medium))
                .background(SearchClickMonitor(isEnabled: searchMonitorEnabled, onMouseDown: requestSearchFocusFromClick))
                .onChange(of: searchService.searchText) { _, newValue in showSearchResults = !newValue.isEmpty }
                .onSubmit { commitSearch() }
                .accessibilityLabel(L10n.Accessibility.search)
                .focused($searchFocused)
                .onExitCommand { collapseSearch() }
                .onChange(of: searchFocused) { _, focused in
                    // Owner decision (2026-12-06): no focus when the window opens, only from a click or a key.
                    let change = SearchFocusPolicy.resolveFocusChange(focused: focused, wasRequested: searchFocusRequested || (!focused && searchInternalClickActive), currentEvent: NSApp.currentEvent?.type)
                    if change.shouldClearPendingRequest { searchFocusRequested = false }
                    if change.shouldRejectFocus { searchFocused = false }; if change.shouldCollapseSearch { collapseSearch() }
                    if focused && !change.shouldRejectFocus && !searchService.searchText.isEmpty { showSearchResults = true }
                    if !focused && !searchInternalClickActive { showSearchResults = false }
                }
            if searchService.isSearching { ProgressView().controlSize(.mini) }
            if locationRowPlan.searchCollapsed && searchExpanded {
                Button { dismissSearch() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Organic.neutral600).frame(width: 24, height: 24).background(Circle().fill(Organic.neutral200))
                }.buttonStyle(.plain).help(L10n.Action.close).accessibilityLabel(L10n.Action.close)
            }
            Button(action: commitSearch) {
                Image(systemName: "arrow.right").font(.system(size: 12, weight: .bold)).foregroundStyle(Organic.accentInk)
                    .frame(width: 32, height: 32).background(Circle().fill(Organic.accent))
            }.buttonStyle(.plain).help("Go to location").accessibilityLabel("Go to location")
        }
        .padding(.leading, 11)
        .padding(.trailing, 6)
        .frame(minWidth: locationRowPlan.searchCollapsed && searchExpanded ? 0 : 180, maxWidth: .infinity)
        .frame(height: 44)
        .background(Capsule(style: .circular).fill(Organic.bg))
        .overlay(Capsule(style: .circular).strokeBorder(Organic.neutral300, lineWidth: 1))
    }

    private var searchResults: some View {
        VStack(spacing: 1) {
            ForEach(searchService.searchResults.prefix(6)) { result in
                Button { applyPlace(result.coordinate, name: result.name) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "mappin.circle")
                            .foregroundStyle(Organic.accent600)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(result.name)
                                .font(Organic.body(12, weight: .bold))
                                .lineLimit(1)
                            Text(result.subtitle)
                                .font(Organic.mono(10))
                                .foregroundStyle(Organic.neutral700)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .frame(width: 360)
        .background(Organic.neutral100)
        .clipShape(RoundedRectangle(cornerRadius: Organic.radiusSM, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Organic.radiusSM, style: .continuous)
                .strokeBorder(Organic.neutral300, lineWidth: 1)
        )
        .shadow(color: Organic.shadow.opacity(0.16), radius: 10, y: 4)
    }

    /// Why the tunnel is not live, in words, without hovering: the pill alone only
    /// said "Tunnel error".
    private var tunnelNotice: (text: String, isError: Bool)? {
        let errorText: String? = {
            if case .error = tunneldManager.state { return tunneldManager.lastError }
            return nil
        }()
        return TunnelNotice.resolve(
            isWaitingForDevice: tunneldManager.isWaitingForDevice,
            isTunnelReconnecting: appState.isTunnelAutoReconnecting && !tunneldManager.isRunning,
            lastReconnectAttemptError: appState.tunnelReconnectLastAttemptError,
            automaticReconnectNotice: appState.automaticReconnectNotice,
            tunnelError: errorText
        ).map { ($0.text, $0.isError) }
    }

    private var displayedConnectionLabel: String {
        appState.connectionChipLabel
    }

    /// The connection phase the chip's color follows: a wait for the lost phone reads as
    /// reconnecting, like its label.
    private var displayedConnectionPhase: LocationConnectionPhase {
        let phase = appState.locationSessionCoordinator.state.connection
        if appState.isAwaitingAutomaticReconnect, case .failed = phase {
            return .reconnecting(previousGeneration: nil, attempt: 0)
        }
        return phase
    }


    /// The five modes as one segmented row: every label in full, or icon-only (UX-3b step d) with the
    /// label kept as the VoiceOver label and in the tooltip.
    private func modePill(iconOnly: Bool, compact: Bool = false) -> some View {
        HStack(spacing: 2) {
            ForEach(AppMode.mapModes) { mode in
                let isActive = selectedMode == mode && cardOpen
                let isSelected = selectedMode == mode
                Button {
                    if selectedMode == mode {
                        cardOpen.toggle()
                        savedOpen = false
                    } else {
                        selectedMode = mode
                    }
                } label: {
                    HStack(spacing: 6) {
                        OrganicGlyphView(glyph: mode.glyph, size: 14)
                        if !iconOnly {
                            Text(mode.localizedLabel)
                                .font(Organic.body(11.5, weight: isSelected ? .bold : .semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isActive ? Organic.accentInk : (isSelected ? Organic.accent800 : Organic.neutral700))
                    .padding(.horizontal, iconOnly ? (compact ? 9 : 13) : 11)
                    .frame(minWidth: iconOnly && compact ? 36 : 44, minHeight: 44)
                    .background(
                        Capsule().fill(isActive ? Organic.accent : (isSelected ? Organic.accent100 : Color.clear))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(iconOnly ? "\(mode.localizedLabel): \(mode.description)" : mode.description)
                .accessibilityLabel(mode.localizedLabel)
                .accessibilityValue(
                    NSLocalizedString(
                        isActive ? "location.mode.state.selected" : "location.mode.state.notSelected",
                        comment: "Location mode selection state"
                    )
                )
                .accessibilityIdentifier(mode.locationAccessibilityIdentifier)
            }
        }
        .fixedSize()
        .background(Capsule().fill(Organic.neutral200))
    }

    /// Saved & History, at the end of the status bar (UX-3).
    private var savedHistoryButton: some View {
        Button {
            savedOpen.toggle()
            if savedOpen {
                cardOpen = false
                coachOpen = false
            }
        } label: {
            Image(systemName: "bookmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(savedOpen ? Organic.accentInk : Organic.neutral700)
                .frame(width: LocationPanelMetrics.savedButtonSize, height: LocationPanelMetrics.savedButtonSize)
                .background(Circle().fill(savedOpen ? Organic.accent : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString("location.savedHistory", comment: "Saved places and location history"))
        .accessibilityLabel(NSLocalizedString("location.savedHistory", comment: "Saved places and location history"))
    }

    private var handleButton: some View {
        Button {
            if savedOpen {
                savedOpen = false
                cardOpen = true
            } else if cardOpen {
                cardOpen = false
            } else {
                cardOpen = true
                coachOpen = false
            }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Organic.neutral600)
                .rotationEffect(.degrees(cardOpen || savedOpen ? 0 : 180))
                .panelHandleTabStyle()
        }
        .buttonStyle(.plain)
        .help(PanelHandlePresentation.label(cardOpen: cardOpen, savedOpen: savedOpen, modeTitle: selectedMode.cardTitle)).accessibilityLabel(PanelHandlePresentation.label(cardOpen: cardOpen, savedOpen: savedOpen, modeTitle: selectedMode.cardTitle))
    }

    private var coachToast: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 10) {
                    Image(systemName: "lightbulb")
                        .foregroundStyle(Organic.accent700)
                    Text(appState.canStartSimulation
                         ? L10n.text("location.coach.ready", "Click the map to set a destination — the card comes to you.")
                         : L10n.text("location.coach.connectFirst", "Connect a device or start the tunnel, then click the map."))
                        .font(Organic.body(12, weight: .semibold))
                        .foregroundStyle(Organic.neutral100)
                    Button(L10n.text("location.coach.dismiss", "Got it")) {
                        coachOpen = false
                        dismissedCoach = true
                    }
                    .buttonStyle(.plain)
                    .font(Organic.body(10, weight: .bold))
                    .foregroundStyle(Organic.accent700)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Organic.neutral100.opacity(0.12))
                    .clipShape(Capsule())
                }
                .padding(.leading, 14)
                .padding(.trailing, 10)
                .padding(.vertical, 9)
                .background(Organic.neutral900)
                .clipShape(Capsule())
                .shadow(color: Organic.shadow.opacity(0.24), radius: 12, y: 6)
                Spacer()
            }
            .padding(.bottom, 20)
        }
        .allowsHitTesting(true)
    }

    /// The map coach opens from the one first-run decision and waits for the welcome sheet.
    private func updateCoach() {
        coachOpen = appState.firstRunGuidance.showsCoach(
            dismissed: dismissedCoach, onboardingShown: appState.showOnboarding, standardLayout: initialState == .standard)
    }

    private func cycleMapStyle() {
        switch mapStyle {
        case .standard: mapStyle = .satellite
        case .satellite: mapStyle = .hybrid
        case .hybrid: mapStyle = .standard
        }
    }

    private func syncCoordFields() {
        if let location = appState.locationPresentation.desiredCoordinate ?? appState.locationPresentation.appliedCoordinate {
            latitudeInput = String(format: "%.6f", location.latitude)
            longitudeInput = String(format: "%.6f", location.longitude)
        }
    }

    private func applyPlace(_ coordinate: LocationCoordinate, name: String) {
        latitudeInput = String(format: "%.6f", coordinate.latitude)
        longitudeInput = String(format: "%.6f", coordinate.longitude)
        addressText = name
        appState.stageLocation(coordinate, for: selectedMode)

        cardOpen = true; savedOpen = false; coachOpen = false; dismissSearch(clearQuery: true)
    }

    private func commitSearch() {
        if let first = searchService.searchResults.first { applyPlace(first.coordinate, name: first.name) }
    }

    private func commitTeleport() {
        guard let lat = Double(latitudeInput), let lon = Double(longitudeInput) else {
            appState.statusMessage = L10n.text("status.invalidCoordinates", "Invalid coordinates")
            return
        }
        let coordinate = LocationCoordinate(latitude: lat, longitude: lon)
        guard coordinate.isValid else {
            appState.statusMessage = L10n.text("status.coordinatesOutOfRange", "Coordinates out of range")
            return
        }
        applyPlace(coordinate, name: addressText)
    }

    private func performMove() {
        if appState.locationPresentation.isMovementActive || appState.isMovementEngineRunning,
           selectedMode == .route || selectedMode == .twospot || selectedMode == .jump {
            Task { await appState.stopSimulation() }
            return
        }
        appState.activeMode = selectedMode == .settings ? .teleport : selectedMode
        let plan = SimulationPlanner.plan(
            mode: appState.activeMode,
            targetLocation: appState.locationPresentation.desiredCoordinate,
            currentLocation: appState.locationPresentation.appliedCoordinate,
            route: appState.currentRoute,
            speed: appState.simulationSpeed,
            jumpIndex: appState.jumpIndex
        )
        if LocationHistoryPolicy.shouldRecord(
            canStartSimulation: appState.canStartSimulation,
            plan: plan
        ), let coordinate = LocationHistoryPolicy.coordinate(for: plan) {
            let name = coordinate == appState.locationPresentation.desiredCoordinate ? addressText : coordinate.formattedShort
            LocationFavoritesManager.shared.recordRecent(name: name, coordinate: coordinate)
            LocationFavoritesManager.shared.rememberPlace(name: name, coordinate: coordinate)
        }
        dismissSearch(clearQuery: true); Task { await appState.startSimulation() }
    }

    private func handleErrorAction(_ action: ErrorHandler.ErrorAction) {
        switch action {
        case .retry:
            Task { await appState.refreshDevices() }
        case .openSettings:
            showSettings = true
        case .startTunneld:
            Task { await appState.startSelectedTunnel() }
        case .enableDeveloperMode:
            break
        case .checkConnection:
            Task { await appState.checkTunneldStatus() }
        }
    }
}

// The status cells of the location row (UX-3b), outside the struct body so it stays under its length limit.
extension ContentView {
    /// Connection, Location, Movement and the applied coordinate: three separate states
    /// and the receipt's coordinate, never one combined light. A value view, so the window's
    /// renders redraw it only when one of them changes.
    private func statusCluster(form: LocationRowPlan.StatusForm, records: Bool) -> some View {
        PlaceNameReader(resolver: appState.placeNameResolver) { placeName in
            LocationStatusStrip(cells: statusCells(placeName: placeName, form: form), showsTitles: form == .titled,
                                recordsFrames: records)
                .equatable()
        }
    }

    /// The four cells. The Applied cell shows a short value (owner option 2, 2026-12-05): the place name
    /// when one is known, else "Applied"; the full coordinate is its tooltip and VoiceOver value and stays
    /// in the map footer. With no acknowledged coordinate it reads None, as before.
    private func statusCells(placeName: String?, form: LocationRowPlan.StatusForm) -> [LocationStatusStrip.Cell] {
        let status = appState.locationPresentation
        let state = appState.locationSessionCoordinator.state
        let applied = AppliedLocationText(coordinate: status.appliedCoordinate, placeName: placeName,
                                          showsName: form.rawValue < LocationRowPlan.StatusForm.appliedShort.rawValue)
        // The compact Ready form only for the presentation's own Ready label (never a tunnel-phase override).
        let connection = ConnectionCellText(
            label: displayedConnectionLabel,
            readyTransport: displayedConnectionLabel == status.connectionLabel ? status.connectionReadyTransport : nil,
            compact: form == .connectionCompact)
        return [
            .init(titleKey: "location.status.domain.connection", value: connection.value,
                  tone: connectionTone(for: displayedConnectionPhase),
                  localizationKey: "accessibility.location.status.connection", id: "location.status.connection",
                  help: connection.help, accessibilityValue: connection.accessibilityValue, glyph: connection.glyph),
            .init(titleKey: "location.status.domain.application", value: status.applicationLabel,
                  tone: status.isSpoofing ? Organic.sage600 : applicationTone(for: state.application),
                  localizationKey: "accessibility.location.status.application", id: "location.status.application"),
            .init(titleKey: "location.status.domain.movement", value: status.movementLabel,
                  tone: movementTone(for: state.movement),
                  localizationKey: "accessibility.location.status.movement", id: "location.status.movement"),
            // Shown only from an acknowledged receipt; the cell keeps its place without one.
            .init(titleKey: "location.status.domain.applied", value: applied.value,
                  tone: status.appliedCoordinate != nil ? Organic.sage600 : Organic.neutral400,
                  localizationKey: "accessibility.location.status.coordinate", id: "location.status.coordinate",
                  help: applied.help, accessibilityValue: applied.accessibilityValue,
                  valueMaxWidth: LocationPanelMetrics.appliedValueMaxWidth)
        ]
    }

    /// The location area's only recovery control: it reapplies the held location over the
    /// current connection and never starts, restarts or stops the tunnel (the tunnel pill
    /// does). Offered only where the held location may not be on the phone; disabled with
    /// a plain reason when the tunnel is not live or nothing is held.
    private func reapplyLocationButton(iconOnly: Bool) -> AnyView? {
        let state = appState.locationSessionCoordinator.state
        guard LocationReapplyAvailability.isOffered(connection: state.connection, application: state.application) else {
            return nil
        }
        let availability = appState.locationReapplyAvailability
        let enabled = availability.isAvailable
        return AnyView(Button { dismissSearch(clearQuery: true); Task { await appState.reapplyLocation() } } label: {
            Label(L10n.text("location.reapply.title", "Reapply location"), systemImage: "arrow.clockwise")
                .labelStyle(LocationActionLabelStyle(iconOnly: iconOnly))
                .font(Organic.body(11.5, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(enabled ? Organic.accent700 : Organic.neutral600)
                .padding(.horizontal, iconOnly ? 0 : 12)
                .frame(width: iconOnly ? LocationPanelMetrics.actionHeight : nil, height: LocationPanelMetrics.actionHeight)
                .background(Capsule(style: .circular).fill(enabled ? Organic.accent100 : Organic.neutral200))
                .overlay(Capsule(style: .circular).strokeBorder(enabled ? Organic.accent300 : Organic.neutral300, lineWidth: 1))
                .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!enabled)
        .help(availability.disabledReason ?? L10n.text("location.reapply.help", "Send the held location to the iPhone again over the current connection"))
        .accessibilityLabel(L10n.text("location.reapply.title", "Reapply location"))
        .accessibilityHint(availability.disabledReason ?? L10n.text("location.reapply.hint", "Sends the held location to the iPhone again over the current connection"))
        .accessibilityIdentifier("location.action.reapply"))
    }

    private func clearLocationButton(iconOnly: Bool) -> some View {
        let canClear = appState.locationPresentation.canClear
        return Button { appState.requestClearLocation() } label: {
            Label(L10n.text("action.clear", "Clear"), systemImage: iconOnly ? "xmark" : "xmark.circle")
                .labelStyle(LocationActionLabelStyle(iconOnly: iconOnly))
                .font(Organic.body(11.5, weight: .bold))
                .foregroundStyle(canClear ? Organic.accent700 : Organic.neutral500)
                .padding(.horizontal, iconOnly ? 0 : 12)
                .frame(width: iconOnly ? LocationPanelMetrics.actionHeight : nil, height: LocationPanelMetrics.actionHeight)
                .background(Capsule(style: .circular).fill(canClear ? Organic.accent100 : Organic.neutral200))
                .overlay(Capsule(style: .circular).strokeBorder(canClear ? Organic.accent400 : Organic.neutral300, lineWidth: 1))
                .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!canClear)
        .help(canClear ? L10n.text("location.clear.help", "Return the iPhone to its real location") : L10n.text("location.clear.disabledHelp", "Clear is unavailable right now"))
        .accessibilityLabel(L10n.text("action.clear", "Clear"))
        .accessibilityHint(L10n.text("location.clear.hint", "Returns the iPhone to its real location"))
        .accessibilityIdentifier("location.action.clear")
    }

    private func connectionTone(for phase: LocationConnectionPhase) -> Color {
        switch phase {
        case .ready: return Organic.sage600
        case .reconnecting: return Organic.accent
        case .failed: return Organic.danger
        case .unavailable: return Organic.neutral500
        }
    }

    private func applicationTone(for phase: LocationApplicationPhase) -> Color {
        switch phase {
        case .active: return Organic.sage600
        case .applying, .uncertain, .clearing: return Organic.accent
        case .lost, .failed: return Organic.danger
        case .idle: return Organic.neutral500
        }
    }

    private func movementTone(for phase: LocationMovementPhase) -> Color {
        switch phase {
        case .moving: return Organic.sage600
        case .paused: return Organic.accent
        case .idle, .completed: return Organic.neutral500
        }
    }
}

#if DEBUG
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(AppState())
    }
}
#endif
