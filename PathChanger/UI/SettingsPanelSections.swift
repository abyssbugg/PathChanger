//
//  SettingsPanelSections.swift
//  PathChanger
//
//  The sections that moved from the removed Settings window into the in-window panel
//  (UX-4, D-UX5): Tunnel, Advanced, Keyboard Shortcuts, Troubleshooting and About.
//

import AppKit
import SwiftUI

// MARK: - Keyboard shortcuts

/// Every app shortcut in one place: the menu commands attach these (`appShortcut`) and the
/// panel lists them, so the list can only name a shortcut that exists.
enum AppShortcut: String, CaseIterable, Identifiable {
    case setLocation, clearLocation, refreshDevices
    case startSimulation, pauseSimulation, stopSimulation
    case openSettings

    var id: String { rawValue }

    var key: KeyEquivalent {
        switch self {
        case .setLocation: return "l"
        case .clearLocation: return "k"
        case .refreshDevices: return "r"
        case .startSimulation: return .space
        case .pauseSimulation: return "p"
        case .stopSimulation: return .escape
        case .openSettings: return ","
        }
    }

    var modifiers: EventModifiers { .command }

    /// The keys as the menu shows them.
    var symbol: String {
        let name: String
        if key == .space {
            name = L10n.SettingsPanel.spaceKey
        } else if key == .escape {
            name = "⎋"
        } else {
            name = String(key.character).uppercased()
        }
        return "⌘" + name
    }

    var title: String {
        switch self {
        case .setLocation: return L10n.SettingsPanel.shortcutSetLocation
        case .clearLocation: return L10n.SettingsPanel.shortcutClearLocation
        case .refreshDevices: return L10n.SettingsPanel.shortcutRefreshDevices
        case .startSimulation: return L10n.SettingsPanel.shortcutStartSimulation
        case .pauseSimulation: return L10n.SettingsPanel.shortcutPauseSimulation
        case .stopSimulation: return L10n.SettingsPanel.shortcutStopSimulation
        case .openSettings: return L10n.SettingsPanel.shortcutOpenSettings
        }
    }
}

extension View {
    /// Attaches one of the listed shortcuts.
    func appShortcut(_ shortcut: AppShortcut) -> some View {
        keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
    }
}

extension AppState {
    var acceptsWindowShortcuts: Bool { !isSettingsPanelShown }
    /// AUD2-3: Location › Clear Location, ⌘K and the location panel's Clear button share this
    /// eligibility and the one confirmation; none of them clears without asking.
    var canRequestClear: Bool { acceptsWindowShortcuts && locationPresentation.canClear }
    func requestClearLocation() { if canRequestClear { isClearConfirmationShown = true } }
}

/// UX-3b owner decision (2026-12-06): the search field takes focus only from the user — a click or a key
/// (Tab) — never by itself when the window opens, so the row keeps its resting layout at launch.
/// AUDIT-18 item 1: explicit `Location › Set Location…` (⌘L) requests expand and focus search,
/// never behind the Settings panel.
enum SearchFocusPolicy {
    struct FocusRequestResult: Equatable {
        let shouldExpand: Bool
        let shouldRequestFocus: Bool
        let shouldFocusImmediately: Bool

        static let ignored = FocusRequestResult(
            shouldExpand: false,
            shouldRequestFocus: false,
            shouldFocusImmediately: false
        )
    }

    struct FocusChangeResult: Equatable {
        let shouldClearPendingRequest: Bool
        let shouldRejectFocus: Bool
        let shouldCollapseSearch: Bool
    }

    struct DeferredFocusResult: Equatable {
        let shouldFocus: Bool
        let shouldClearPendingRequest: Bool
        let shouldCollapseSearch: Bool
    }

    static func acceptsFocus(during event: NSEvent.EventType?) -> Bool {
        guard let event else { return false }
        return [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown].contains(event)
    }

    static func resolveFocusRequest(
        showSettings: Bool, isSettingsPanelShown: Bool, isSearchCollapsed: Bool, isSearchExpanded: Bool
    ) -> FocusRequestResult {
        guard !showSettings, !isSettingsPanelShown else { return .ignored }
        return FocusRequestResult(shouldExpand: true, shouldRequestFocus: true,
                                  shouldFocusImmediately: !isSearchCollapsed || isSearchExpanded)
    }

    static func resolveFocusChange(
        focused: Bool, wasRequested: Bool, currentEvent: NSEvent.EventType?
    ) -> FocusChangeResult {
        if focused {
            return FocusChangeResult(shouldClearPendingRequest: true,
                                     shouldRejectFocus: !wasRequested && !acceptsFocus(during: currentEvent),
                                     shouldCollapseSearch: false)
        }
        return FocusChangeResult(shouldClearPendingRequest: false, shouldRejectFocus: false,
                                 shouldCollapseSearch: !wasRequested)
    }

    static func resolveDeferredFocusAttempt(
        showSettings: Bool, isSettingsPanelShown: Bool, isSearchFocused: Bool
    ) -> DeferredFocusResult {
        guard !showSettings, !isSettingsPanelShown else {
            return DeferredFocusResult(shouldFocus: false, shouldClearPendingRequest: true, shouldCollapseSearch: true)
        }
        if isSearchFocused {
            return DeferredFocusResult(shouldFocus: false, shouldClearPendingRequest: true, shouldCollapseSearch: false)
        }
        return DeferredFocusResult(shouldFocus: true, shouldClearPendingRequest: false, shouldCollapseSearch: false)
    }

    static func resolveLayoutTransition(
        isSearchCollapsed: Bool, isSearchExpanded: Bool, isSearchFocused: Bool,
        searchFocusRequested: Bool, isSettingsOpen: Bool
    ) -> FocusRequestResult {
        guard !isSettingsOpen, isSearchFocused || searchFocusRequested else { return .ignored }
        if isSearchCollapsed {
            return FocusRequestResult(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: isSearchExpanded)
        }
        return FocusRequestResult(shouldExpand: false, shouldRequestFocus: true, shouldFocusImmediately: true)
    }
}

// MARK: - Showing the panel

extension View {
    /// Keeps the window's panel state and AppState's flag in step: the panel reports that it
    /// is shown, and ⌘, or the app menu's Settings… set the flag to show it (UX-4).
    func mirrorsSettingsPanel(_ shown: Binding<Bool>, flag: Binding<Bool>) -> some View {
        onChange(of: shown.wrappedValue) { _, isShown in
            flag.wrappedValue = isShown
        }
        .onChange(of: flag.wrappedValue) { _, isShown in
            if isShown != shown.wrappedValue { shown.wrappedValue = isShown }
        }
    }
}

// MARK: - About

/// The version and build the bundle carries; nothing is hard-coded.
struct AppVersionInfo: Equatable {
    static let documentationURL = URL(string: "https://github.com/abyssbugg/PathChanger")
    static var current: AppVersionInfo { AppVersionInfo(infoDictionary: Bundle.main.infoDictionary) }

    let version: String?
    let build: String?

    init(infoDictionary: [String: Any]?) {
        version = infoDictionary?["CFBundleShortVersionString"] as? String
        build = infoDictionary?["CFBundleVersion"] as? String
    }

    var display: String {
        guard let version else { return L10n.SettingsPanel.unknownVersion }
        guard let build else { return version }
        return String(format: L10n.SettingsPanel.versionAndBuild, version, build)
    }
}

// MARK: - Tunnel controls

/// What the panel's tunnel button does, in the removed Settings window's order: Stop while
/// running, Stop Reconnecting while the automatic reconnect runs, Starting… (disabled),
/// Reconnect after an error, otherwise Start.
enum SettingsTunnelControl: Equatable {
    case stop, stopReconnecting, starting, reconnect, start

    enum Press: Equatable { case done, confirmStop }

    static func resolve(isRunning: Bool, isAutoReconnecting: Bool, isStarting: Bool, isError: Bool) -> Self {
        if isRunning { return .stop }
        if isAutoReconnecting { return .stopReconnecting }
        if isStarting { return .starting }
        if isError { return .reconnect }
        return .start
    }

    var title: String {
        switch self {
        case .stop: return L10n.SettingsPanel.stopTunnel
        case .stopReconnecting: return L10n.SettingsPanel.stopReconnecting
        case .starting: return L10n.SettingsPanel.starting
        case .reconnect: return L10n.SettingsPanel.reconnectTunnel
        case .start: return L10n.SettingsPanel.startTunnel
        }
    }

    /// Stop asks first while a location is held over the tunnel, as the window did.
    @MainActor
    func press(_ actions: any SettingsTunnelActions) -> Press {
        switch self {
        case .stop:
            if actions.requiresLocationQuitDecision { return .confirmStop }
            actions.stopTunnel()
        case .stopReconnecting:
            actions.stopTunnelReconnect()
        case .starting:
            break
        case .reconnect:
            Task { await actions.reconnectTunnel() }
        case .start:
            Task { await actions.startSelectedTunnel() }
        }
        return .done
    }

    /// The confirmation's Stop Tunnel.
    @MainActor
    static func confirmStop(_ actions: any SettingsTunnelActions) {
        actions.stopTunnel()
    }
}

/// The calls the tunnel button makes.
@MainActor
protocol SettingsTunnelActions {
    var requiresLocationQuitDecision: Bool { get }
    func stopTunnel()
    func stopTunnelReconnect()
    func reconnectTunnel() async
    func startSelectedTunnel() async
}

/// The removed Settings window's calls, unchanged: the tunnel manager stops; AppState
/// stops the reconnect, reconnects and starts (latches and recovery stay theirs).
@MainActor
struct AppSettingsTunnelActions: SettingsTunnelActions {
    let appState: AppState
    let tunnel: TunneldManager
    var requiresLocationQuitDecision: Bool { appState.requiresLocationQuitDecision }
    func stopTunnel() { tunnel.stopTunnel() }
    func stopTunnelReconnect() { appState.stopTunnelReconnect() }
    func reconnectTunnel() async { await appState.reconnectTunnel() }
    func startSelectedTunnel() async { await appState.startSelectedTunnel() }
}

// MARK: - Sections

extension OrganicSettingsSheet {
    static let commandTimeoutChoices: [Double] = [15, 30, 45, 60]

    var tunnelControlActions: AppSettingsTunnelActions {
        AppSettingsTunnelActions(appState: appState, tunnel: tunneldManager)
    }

    var tunnelControl: SettingsTunnelControl {
        var isError = false
        if case .error = tunneldManager.state { isError = true }
        return SettingsTunnelControl.resolve(
            isRunning: tunneldManager.isRunning,
            isAutoReconnecting: appState.isTunnelAutoReconnecting,
            isStarting: tunneldManager.isStarting,
            isError: isError
        )
    }

    var tunnelSection: some View {
        section(L10n.SettingsPanel.tunnel) {
            row(L10n.SettingsPanel.tunnelStatus, tunnelStatusDetail) {
                tunnelButton(tunnelControl)
            }
            if let error = tunneldManager.lastError {
                divider
                row(L10n.SettingsPanel.lastError, error) { EmptyView() }
            }
        }
    }

    private var tunnelStatusDetail: String {
        var status = tunneldManager.isStarting ? L10n.SettingsPanel.starting
            : tunneldManager.isRunning ? L10n.SettingsPanel.running : L10n.SettingsPanel.notRunning
        if let mode = tunneldManager.activeMode { status += " (\(mode.rawValue))" }
        guard let message = tunneldManager.statusMessage else { return status }
        return status + " · " + message
    }

    private func tunnelButton(_ control: SettingsTunnelControl) -> some View {
        Button(control.title) {
            if control.press(tunnelControlActions) == .confirmStop { confirmTunnelStop = true }
        }
        .buttonStyle(OrganicOutlineButtonStyle(tone: control == .stop || control == .stopReconnecting ? .danger : .accent))
        .disabled(control == .starting)
        .accessibilityIdentifier("settings.tunnel.control")
        // The window's dialog left with its Stop button; so does this one.
        .onChange(of: control) { _, now in if now != .stop { confirmTunnelStop = false } }
        .confirmationDialog(L10n.SettingsPanel.stopConfirmTitle, isPresented: $confirmTunnelStop) {
            Button(L10n.SettingsPanel.stopTunnel, role: .destructive) {
                SettingsTunnelControl.confirmStop(tunnelControlActions)
            }
            Button(L10n.SettingsPanel.cancel, role: .cancel) {}
        } message: {
            Text(L10n.SettingsPanel.stopConfirmMessage)
        }
    }

    var advancedSection: some View {
        section(L10n.SettingsPanel.advanced) {
            row(L10n.SettingsPanel.commandTimeout, L10n.SettingsPanel.commandTimeoutDetail) {
                OrganicSegmented(
                    options: Self.commandTimeoutChoices,
                    selection: appSettings.commandTimeout,
                    title: { String(format: L10n.SettingsPanel.seconds, Int($0)) },
                    onSelect: { appSettings.commandTimeout = $0 }
                )
                .fixedSize()
            }
        }
    }

    var shortcutsSection: some View {
        section(L10n.SettingsPanel.shortcuts) {
            ForEach(AppShortcut.allCases) { shortcut in
                if shortcut != AppShortcut.allCases.first { divider }
                row(shortcut.title, nil) {
                    Text(shortcut.symbol)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Organic.accent700)
                }
                .accessibilityIdentifier("settings.shortcut.\(shortcut.rawValue)")
            }
        }
    }

    var troubleshootingSection: some View {
        section(L10n.SettingsPanel.troubleshooting) {
            row(L10n.SettingsPanel.runDiagnostics, L10n.SettingsPanel.runDiagnosticsDetail) {
                Button(L10n.SettingsPanel.run) { showDiagnostics = true }
                    .buttonStyle(OrganicOutlineButtonStyle(tone: .accent))
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsSheet()
                .environmentObject(appState)
        }
    }

    var aboutSection: some View {
        section(L10n.SettingsPanel.about) {
            row(L10n.SettingsPanel.version, nil) { aboutValue(Text(AppVersionInfo.current.display)) }
            divider
            SettingsUpdatesRows(
                row: { title, subtitle, control in row(title, subtitle) { control } },
                divider: { divider }
            )
            divider
            row(L10n.SettingsPanel.iosSupport, nil) { aboutValue(Text(L10n.SettingsPanel.iosSupportValue)) }
            if let url = AppVersionInfo.documentationURL {
                divider
                row(L10n.SettingsPanel.documentation, nil) {
                    Link(L10n.SettingsPanel.open, destination: url)
                        .buttonStyle(OrganicOutlineButtonStyle(tone: .accent))
                }
            }
        }
    }

    private func aboutValue(_ text: Text) -> some View {
        text.font(Organic.body(12)).foregroundStyle(Organic.neutral700)
    }
}

/// In-app Sparkle update rows inside Settings → About, observing `UpdaterLaunch` live
/// without instantiating Sparkle in test hosts.
struct SettingsUpdatesRows<Row: View, DividerView: View>: View {
    @Environment(\.updaterLaunch) private var environmentUpdater
    let row: (String, String?, AnyView) -> Row
    let divider: () -> DividerView

    var body: some View {
        SettingsUpdatesObservedRows(
            updaterLaunch: environmentUpdater ?? UpdaterLaunch.unavailable,
            row: row,
            divider: divider
        )
    }
}

private struct SettingsUpdatesObservedRows<Row: View, DividerView: View>: View {
    @ObservedObject var updaterLaunch: UpdaterLaunch
    let row: (String, String?, AnyView) -> Row
    let divider: () -> DividerView

    var body: some View {
        let status = UpdateStatusText.lastChecked(
            date: updaterLaunch.lastUpdateCheckDate,
            isAvailable: updaterLaunch.isAvailable
        )
        VStack(spacing: 0) {
            row(L10n.SettingsPanel.updates, status, AnyView(
                Button(L10n.SettingsPanel.checkForUpdates) {
                    updaterLaunch.checkForUpdates()
                }
                .buttonStyle(OrganicOutlineButtonStyle(tone: .accent))
                .disabled(!updaterLaunch.canCheckForUpdates)
                .accessibilityIdentifier("settings.updates.check")
            ))
            divider()
            row(L10n.SettingsPanel.automaticUpdates, L10n.SettingsPanel.automaticUpdatesDetail, AnyView(
                Toggle(
                    L10n.SettingsPanel.automaticUpdates,
                    isOn: Binding(
                        get: { updaterLaunch.automaticallyChecksForUpdates },
                        set: { updaterLaunch.setAutomaticallyChecksForUpdates($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Organic.sage600)
                .disabled(!updaterLaunch.isAvailable)
                .accessibilityIdentifier("settings.updates.autoCheck")
            ))
        }
    }
}
