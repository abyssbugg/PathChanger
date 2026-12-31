//
//  LocalizationHelper.swift
//  PathChanger
//
//  Provides localization utilities and extensions for SwiftUI
//

import SwiftUI

// MARK: - Localized String Keys

/// Namespace for all localization string keys organized by category
enum L10n {
    /// D5: a localized text whose English is written once, at the call site, and must equal the `en` entry
    /// (`LocalizationCoverageTests` checks both tables).
    static func text(_ key: String, _ english: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: .main, value: english, comment: "")
    }

    // MARK: - App
    enum App {
        static let name = LocalizedStringKey("app.name")
        static func version(_ version: String) -> String {
            String(format: NSLocalizedString("app.version", comment: ""), version)
        }
    }

    // MARK: - Common Actions
    enum Action {
        static let cancel = LocalizedStringKey("action.cancel")
        static let confirm = LocalizedStringKey("action.confirm")
        static let done = LocalizedStringKey("action.done")
        static let save = LocalizedStringKey("action.save")
        static let delete = LocalizedStringKey("action.delete")
        static let close = LocalizedStringKey("action.close")
        static let refresh = LocalizedStringKey("action.refresh")
        static let start = LocalizedStringKey("action.start")
        static let stop = LocalizedStringKey("action.stop")
        static let pause = LocalizedStringKey("action.pause")
        static let resume = LocalizedStringKey("action.resume")
        static let clear = LocalizedStringKey("action.clear")
        static let copy = LocalizedStringKey("action.copy")
        static let search = LocalizedStringKey("action.search")
        static let settings = LocalizedStringKey("action.settings")
        static let help = LocalizedStringKey("action.help")
    }

    // MARK: - Onboarding
    enum Onboarding {
        static let welcomeTitle = LocalizedStringKey("onboarding.welcome.title")
        static let welcomeSubtitle = LocalizedStringKey("onboarding.welcome.subtitle")
        static let step1Title = LocalizedStringKey("onboarding.step1.title")
        static let step1Description = LocalizedStringKey("onboarding.step1.description")
        static let step2Title = LocalizedStringKey("onboarding.step2.title")
        static let step2Description = LocalizedStringKey("onboarding.step2.description")
        static let step3Title = LocalizedStringKey("onboarding.step3.title")
        static let step3Description = LocalizedStringKey("onboarding.step3.description")
        static let getStarted = LocalizedStringKey("onboarding.getStarted")
        static let skip = LocalizedStringKey("onboarding.skip")
        static let next = LocalizedStringKey("onboarding.next")
        static let previous = LocalizedStringKey("onboarding.previous")
        /// AUD2-8: the dependency card names the managed runtime's Python, not a system one.
        static func pythonTitle(_ version: String) -> String {
            String(format: NSLocalizedString("onboarding.python.title", comment: "Onboarding dependency card; %@ is the managed runtime's Python version"), version)
        }
        static func pythonDetail(_ version: String) -> String {
            String(format: NSLocalizedString("onboarding.python.detail", comment: "Onboarding dependency card; %1$@ is the managed runtime's Python version"), version)
        }
    }

    // MARK: - Sidebar
    enum Sidebar {
        static let devices = LocalizedStringKey("sidebar.devices")
        static let simulation = LocalizedStringKey("sidebar.simulation")
        static let routes = LocalizedStringKey("sidebar.routes")
        static let settings = LocalizedStringKey("sidebar.settings")
        static let noDevices = LocalizedStringKey("sidebar.noDevices")
        static let refreshDevices = LocalizedStringKey("sidebar.refreshDevices")
        static func deviceCount(_ count: Int) -> String {
            String(format: NSLocalizedString("sidebar.deviceCount", comment: ""), count)
        }
    }

    // MARK: - Device
    enum Device {
        static let connected = LocalizedStringKey("device.connected")
        static let disconnected = LocalizedStringKey("device.disconnected")
        static let usb = LocalizedStringKey("device.usb")
        static let wifi = LocalizedStringKey("device.wifi")
        static let unknown = LocalizedStringKey("device.unknown")
        static let select = LocalizedStringKey("device.select")
        static let multiSelect = LocalizedStringKey("device.multiSelect")
        static func selectedCount(_ count: Int) -> String {
            String(format: NSLocalizedString("device.selectedCount", comment: ""), count)
        }
        static func lastLocation(_ location: String) -> String {
            String(format: NSLocalizedString("device.lastLocation", comment: ""), location)
        }
        static let noLocation = LocalizedStringKey("device.noLocation")
    }

    // MARK: - Simulation
    enum Simulation {
        static let title = LocalizedStringKey("simulation.title")
        static let coordinates = LocalizedStringKey("simulation.coordinates")
        static let latitude = LocalizedStringKey("simulation.latitude")
        static let longitude = LocalizedStringKey("simulation.longitude")
        static let setLocation = LocalizedStringKey("simulation.setLocation")
        static let clearLocation = LocalizedStringKey("simulation.clearLocation")
        static let currentLocation = LocalizedStringKey("simulation.currentLocation")
        static let searchPlaceholder = LocalizedStringKey("simulation.searchPlaceholder")
        static let tapToSetLocation = LocalizedStringKey("simulation.tapToSetLocation")
        static let manualInput = LocalizedStringKey("simulation.manualInput")
    }

    // MARK: - Joystick
    enum Joystick {
        static let title = LocalizedStringKey("joystick.title")
        static let enable = LocalizedStringKey("joystick.enable")
        static let disable = LocalizedStringKey("joystick.disable")
        static let speed = LocalizedStringKey("joystick.speed")
        static let speedWalk = LocalizedStringKey("joystick.speedWalk")
        static let speedRun = LocalizedStringKey("joystick.speedRun")
        static let speedBike = LocalizedStringKey("joystick.speedBike")
        static let speedCar = LocalizedStringKey("joystick.speedCar")
        static let hint = LocalizedStringKey("joystick.hint")
    }

    // MARK: - Route
    enum Route {
        static let title = LocalizedStringKey("route.title")
        static let start = LocalizedStringKey("route.start")
        static let stop = LocalizedStringKey("route.stop")
        static let pause = LocalizedStringKey("route.pause")
        static let resume = LocalizedStringKey("route.resume")
        static func speed(_ multiplier: String) -> String {
            String(format: NSLocalizedString("route.speed", comment: ""), multiplier)
        }
        static func progress(_ percent: Int) -> String {
            String(format: NSLocalizedString("route.progress", comment: ""), percent)
        }
        static let loop = LocalizedStringKey("route.loop")
        static let pingPong = LocalizedStringKey("route.pingPong")
        static let importGPX = LocalizedStringKey("route.import")
        static let exportGPX = LocalizedStringKey("route.export")
        static let library = LocalizedStringKey("route.library")
        static let noRoute = LocalizedStringKey("route.noRoute")
        /// Heading of the stop options in Jump, Two-Spot and Multi-Spot (D-UX3).
        static var atEachStop: String { NSLocalizedString("route.atEachStop", comment: "Stop options heading") }
        static func pointCount(_ count: Int) -> String {
            String(format: NSLocalizedString("route.pointCount", comment: ""), count)
        }
    }

    // MARK: - Settings
    enum Settings {
        static let title = LocalizedStringKey("settings.title")
        static let general = LocalizedStringKey("settings.general")
        static let advanced = LocalizedStringKey("settings.advanced")
        static let about = LocalizedStringKey("settings.about")

        enum General {
            static let autoStartTunnel = LocalizedStringKey("settings.general.autoStartTunnel")
            static let autoStartTunnelDesc = LocalizedStringKey("settings.general.autoStartTunnelDesc")
            static let rememberLastLocation = LocalizedStringKey("settings.general.rememberLastLocation")
            static let rememberLastLocationDesc = LocalizedStringKey("settings.general.rememberLastLocationDesc")
        }

        enum Appearance {
            static let mapStyle = LocalizedStringKey("settings.appearance.mapStyle")
            static let mapStyleStandard = LocalizedStringKey("settings.appearance.mapStyleStandard")
            static let mapStyleSatellite = LocalizedStringKey("settings.appearance.mapStyleSatellite")
            static let mapStyleHybrid = LocalizedStringKey("settings.appearance.mapStyleHybrid")
        }

        enum Advanced {
            static let tunnelMode = LocalizedStringKey("settings.advanced.tunnelMode")
            static let tunnelModeAuto = LocalizedStringKey("settings.advanced.tunnelModeAuto")
            static let tunnelModeUSB = LocalizedStringKey("settings.advanced.tunnelModeUSB")
            static let tunnelModeWiFi = LocalizedStringKey("settings.advanced.tunnelModeWiFi")
            static let pythonPath = LocalizedStringKey("settings.advanced.pythonPath")
            static let pythonPathAuto = LocalizedStringKey("settings.advanced.pythonPathAuto")
            static let rateLimit = LocalizedStringKey("settings.advanced.rateLimit")
            static let rateLimitDesc = LocalizedStringKey("settings.advanced.rateLimitDesc")
        }
    }

    // MARK: - Settings panel sections moved from the removed Settings window (UX-4)
    /// The Diagnostics sheet's tunnel endpoint block (UX-4b).
    enum Diagnostics {
        static var tunnelEndpoint: String { NSLocalizedString("diagnostics.tunnelEndpoint", comment: "Diagnostics heading") }
        static var tunnelAddress: String { NSLocalizedString("diagnostics.tunnelAddress", comment: "Diagnostics: RSD address, %@ is the address") }
        static var tunnelPort: String { NSLocalizedString("diagnostics.tunnelPort", comment: "Diagnostics: RSD port, %@ is the port number") }
        static var tunnelInterface: String { NSLocalizedString("diagnostics.tunnelInterface", comment: "Diagnostics: network interface, %@ is its name") }
    }

    enum SettingsPanel {
        static var tunnel: String { NSLocalizedString("settingsPanel.tunnel", comment: "Settings panel") }
        static var tunnelStatus: String { NSLocalizedString("settingsPanel.tunnel.status", comment: "Settings panel") }
        static var lastError: String { NSLocalizedString("settingsPanel.tunnel.lastError", comment: "Settings panel") }
        static var starting: String { NSLocalizedString("settingsPanel.tunnel.starting", comment: "Settings panel") }
        static var running: String { NSLocalizedString("settingsPanel.tunnel.running", comment: "Settings panel") }
        static var notRunning: String { NSLocalizedString("settingsPanel.tunnel.notRunning", comment: "Settings panel") }
        static var stopReconnecting: String { NSLocalizedString("settingsPanel.tunnel.stopReconnecting", comment: "Settings panel") }
        static var reconnectTunnel: String { NSLocalizedString("settingsPanel.tunnel.reconnect", comment: "Settings panel") }
        static var stopConfirmTitle: String { NSLocalizedString("settingsPanel.tunnel.stopConfirm.title", comment: "Settings panel") }
        static var stopConfirmMessage: String { NSLocalizedString("settingsPanel.tunnel.stopConfirm.message", comment: "Settings panel") }
        static var commandTimeout: String { NSLocalizedString("settingsPanel.commandTimeout", comment: "Settings panel") }
        static var commandTimeoutDetail: String { NSLocalizedString("settingsPanel.commandTimeout.detail", comment: "Settings panel") }
        static var seconds: String { NSLocalizedString("settingsPanel.seconds", comment: "Settings panel") }
        static var shortcuts: String { NSLocalizedString("settingsPanel.shortcuts", comment: "Settings panel") }
        static var spaceKey: String { NSLocalizedString("settingsPanel.key.space", comment: "Settings panel") }
        static var shortcutSetLocation: String { NSLocalizedString("settingsPanel.shortcut.setLocation", comment: "Settings panel") }
        static var shortcutClearLocation: String { NSLocalizedString("settingsPanel.shortcut.clearLocation", comment: "Settings panel") }
        static var shortcutRefreshDevices: String { NSLocalizedString("settingsPanel.shortcut.refreshDevices", comment: "Settings panel") }
        static var shortcutStartSimulation: String { NSLocalizedString("settingsPanel.shortcut.startSimulation", comment: "Settings panel") }
        static var shortcutPauseSimulation: String { NSLocalizedString("settingsPanel.shortcut.pauseSimulation", comment: "Settings panel") }
        static var shortcutStopSimulation: String { NSLocalizedString("settingsPanel.shortcut.stopSimulation", comment: "Settings panel") }
        static var shortcutOpenSettings: String { NSLocalizedString("settingsPanel.shortcut.openSettings", comment: "Settings panel") }
        static var troubleshooting: String { NSLocalizedString("settingsPanel.troubleshooting", comment: "Settings panel") }
        static var runDiagnostics: String { NSLocalizedString("settingsPanel.runDiagnostics", comment: "Settings panel") }
        static var runDiagnosticsDetail: String { NSLocalizedString("settingsPanel.runDiagnostics.detail", comment: "Settings panel") }
        static var run: String { NSLocalizedString("settingsPanel.run", comment: "Settings panel") }
        static var version: String { NSLocalizedString("settingsPanel.version", comment: "Settings panel") }
        static var versionAndBuild: String { NSLocalizedString("settingsPanel.versionAndBuild", comment: "Settings panel") }
        static var unknownVersion: String { NSLocalizedString("settingsPanel.version.unknown", comment: "Settings panel") }
        static var updates: String { NSLocalizedString("settingsPanel.updates", comment: "Settings panel") }
        static var checkForUpdates: String { NSLocalizedString("settingsPanel.updates.check", comment: "Settings panel") }
        static var automaticUpdates: String { NSLocalizedString("settingsPanel.updates.automatic", comment: "Settings panel") }
        static var automaticUpdatesDetail: String { NSLocalizedString("settingsPanel.updates.automatic.detail", comment: "Settings panel") }
        static var updatesLastChecked: String { NSLocalizedString("settingsPanel.updates.lastChecked", comment: "Settings panel") }
        static var updatesNeverChecked: String { NSLocalizedString("settingsPanel.updates.neverChecked", comment: "Settings panel") }
        static var updatesUnavailable: String { NSLocalizedString("settingsPanel.updates.unavailable", comment: "Settings panel") }
        static var iosSupport: String { NSLocalizedString("settingsPanel.iosSupport", comment: "Settings panel") }
        static var iosSupportValue: String { NSLocalizedString("settingsPanel.iosSupport.value", comment: "Settings panel") }
        static var documentation: String { NSLocalizedString("settingsPanel.documentation", comment: "Settings panel") }
        static var open: String { NSLocalizedString("settingsPanel.open", comment: "Settings panel") }
        static var menuItem: String { NSLocalizedString("settingsPanel.menuItem", comment: "Settings panel") }
        static var startTunnel: String { NSLocalizedString("tunnel.start", comment: "Settings panel") }
        static var stopTunnel: String { NSLocalizedString("tunnel.stop", comment: "Settings panel") }
        static var cancel: String { NSLocalizedString("action.cancel", comment: "Settings panel") }
        static var advanced: String { NSLocalizedString("settings.advanced", comment: "Settings panel") }
        static var about: String { NSLocalizedString("settings.about", comment: "Settings panel") }
    }

    // MARK: - Tunnel
    enum Tunnel {
        static let status = LocalizedStringKey("tunnel.status")
        static let connected = LocalizedStringKey("tunnel.connected")
        static let disconnected = LocalizedStringKey("tunnel.disconnected")
        static let connecting = LocalizedStringKey("tunnel.connecting")
        static let error = LocalizedStringKey("tunnel.error")
        static let start = LocalizedStringKey("tunnel.start")
        static let stop = LocalizedStringKey("tunnel.stop")
        static let restart = LocalizedStringKey("tunnel.restart")
        static let modeUSB = LocalizedStringKey("tunnel.modeUSB")
        static let modeWiFi = LocalizedStringKey("tunnel.modeWiFi")
    }

    // MARK: - Errors
    enum Error {
        static let title = LocalizedStringKey("error.title")
        static let unknown = LocalizedStringKey("error.unknown")
        static let deviceNotFound = LocalizedStringKey("error.deviceNotFound")
        static let tunnelNotRunning = LocalizedStringKey("error.tunnelNotRunning")
        static let invalidCoordinates = LocalizedStringKey("error.invalidCoordinates")
        static let rateLimited = LocalizedStringKey("error.rateLimited")
        static let timeout = LocalizedStringKey("error.timeout")
        static let developerModeRequired = LocalizedStringKey("error.developerModeRequired")
        static let pythonNotFound = LocalizedStringKey("error.pythonNotFound")
        static let pymobiledeviceNotFound = LocalizedStringKey("error.pymobiledeviceNotFound")
        static let connectionFailed = LocalizedStringKey("error.connectionFailed")
    }

    // MARK: - Toasts
    enum Toast {
        static let locationSet = LocalizedStringKey("toast.locationSet")
        static let locationCleared = LocalizedStringKey("toast.locationCleared")
        static func deviceConnected(_ name: String) -> String {
            String(format: NSLocalizedString("toast.deviceConnected", comment: ""), name)
        }
        static func deviceDisconnected(_ name: String) -> String {
            String(format: NSLocalizedString("toast.deviceDisconnected", comment: ""), name)
        }
        static let routeStarted = LocalizedStringKey("toast.routeStarted")
        static let routeStopped = LocalizedStringKey("toast.routeStopped")
        static let settingsSaved = LocalizedStringKey("toast.settingsSaved")
        static let copied = LocalizedStringKey("toast.copied")
        static let queued = LocalizedStringKey("toast.queued")
    }

    // MARK: - Accessibility
    enum Accessibility {
        static let map = LocalizedStringKey("accessibility.map")
        static let joystick = LocalizedStringKey("accessibility.joystick")
        static let deviceList = LocalizedStringKey("accessibility.deviceList")
        static let coordinateInput = LocalizedStringKey("accessibility.coordinateInput")
        static let setLocationButton = LocalizedStringKey("accessibility.setLocationButton")
        static let clearLocationButton = LocalizedStringKey("accessibility.clearLocationButton")
        static let refreshButton = LocalizedStringKey("accessibility.refreshButton")
        static let startRouteButton = LocalizedStringKey("accessibility.startRouteButton")
        static let stopRouteButton = LocalizedStringKey("accessibility.stopRouteButton")

        // UI-008 (2026-12-09): VoiceOver names for the one-row panel, Saved & History, map stops and onboarding.
        static var search: String { NSLocalizedString("accessibility.search", comment: "Search field and collapsed search button") }
        static var searchPlaceholder: String { NSLocalizedString("search.placeholder", comment: "Search field placeholder and tooltip") }
        static var locationStatus: String { NSLocalizedString("accessibility.location.status", comment: "Location status group") }
        static var savedClose: String { NSLocalizedString("accessibility.saved.close", comment: "Close the Saved & History card") }
        static var savedSelectHint: String { NSLocalizedString("accessibility.saved.select.hint", comment: "Saved place row hint") }
        static var mapRemoveStop: String { NSLocalizedString("accessibility.map.removeStop", comment: "Map stop action") }
        static var closeDiagnostics: String { NSLocalizedString("accessibility.diagnostics.close", comment: "Close the Diagnostics sheet") }
        static var dismissNotification: String { NSLocalizedString("accessibility.toast.dismiss", comment: "Dismiss a toast notification") }
        static var hidePanel: String { NSLocalizedString("accessibility.panel.hide", comment: "Hide the active mode panel") }

        static func showPanel(_ modeTitle: String) -> String {
            String(format: NSLocalizedString("accessibility.panel.show", comment: "Show the mode panel"), modeTitle)
        }

        static func closeModeCard(_ modeTitle: String) -> String {
            String(format: NSLocalizedString("accessibility.panel.closeCard", comment: "Close the mode card"), modeTitle)
        }

        static func savedRemove(_ name: String, tab: SavedTab) -> String {
            let format: String
            switch tab {
            case .favorites: format = NSLocalizedString("accessibility.saved.remove.favorites", comment: "Remove a saved place")
            case .places: format = NSLocalizedString("accessibility.saved.remove.places", comment: "Remove a saved place")
            case .recent: format = NSLocalizedString("accessibility.saved.remove.recent", comment: "Remove a saved place")
            }
            return String(format: format, name)
        }

        static func savedClear(_ tab: SavedTab) -> String {
            switch tab {
            case .favorites: return NSLocalizedString("accessibility.saved.clear.favorites", comment: "Clear a Saved & History tab")
            case .places: return NSLocalizedString("accessibility.saved.clear.places", comment: "Clear a Saved & History tab")
            case .recent: return NSLocalizedString("accessibility.saved.clear.recent", comment: "Clear a Saved & History tab")
            }
        }

        static func mapStop(_ number: Int) -> String {
            String(format: NSLocalizedString("accessibility.map.stop", comment: "Map stop number"), number)
        }

        static func onboardingProgress(step: Int, of total: Int) -> String {
            String(format: NSLocalizedString("accessibility.onboarding.progress", comment: "Onboarding step"), step, total)
        }
    }

    // MARK: - Dependencies
    enum Dependency {
        static let title = LocalizedStringKey("dependency.title")
        static let message = LocalizedStringKey("dependency.message")
        static let python = LocalizedStringKey("dependency.python")
        static let pymobiledevice = LocalizedStringKey("dependency.pymobiledevice")
        static let installInstructions = LocalizedStringKey("dependency.installInstructions")
    }
}

// MARK: - String Extension for Localization

extension String {
    /// Returns the localized version of the string
    var localized: String {
        NSLocalizedString(self, comment: "")
    }

    /// Returns the localized version with format arguments
    func localized(with arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(self, comment: ""), arguments: arguments)
    }
}

// MARK: - LocalizedStringKey Helpers

extension LocalizedStringKey {
    /// Creates a LocalizedStringKey from a string key
    static func key(_ key: String) -> LocalizedStringKey {
        LocalizedStringKey(key)
    }
}

// MARK: - View Extension for Localized Accessibility

extension View {
    /// Adds a localized accessibility label
    func localizedAccessibilityLabel(_ key: LocalizedStringKey) -> some View {
        self.accessibilityLabel(key)
    }

    /// Adds a localized accessibility hint
    func localizedAccessibilityHint(_ key: LocalizedStringKey) -> some View {
        self.accessibilityHint(key)
    }
}

extension AppState {
    /// AUD2-9: what is known after a confirmed close. Closing the connection is the designed
    /// end of the simulated location (Stage 2 H6/D5), but the app did not observe the phone's
    /// location, so the message does not claim the phone is back on its real location.
    static var tunnelStoppedByClosingMessage: String { L10n.text("tunnel.stop.closeConfirmed", "Tunnel stopped — the simulated location was ended by closing the connection") }

    /// D6: Stop or Retry Disconnect asked the helper to close the held connection, but the
    /// close was not confirmed over a live link. The location may still be held.
    static var tunnelStopCloseSentMessage: String { L10n.text("tunnel.stop.closeSent", "Tunnel stopped — PathChanger asked the phone to close the connection but couldn't confirm it closed, so the phone may still show the simulated location") }
    /// D6: no close reached the held connection (helper unreachable or the device unidentified).
    static var tunnelStopCloseNotSentMessage: String { L10n.text("tunnel.stop.closeNotSent", "Tunnel stopped — PathChanger couldn't reach the phone's connection to close it, so the phone may still show the simulated location") }

    /// D6: the status line for an unconfirmed disconnect outcome; nil when the outcome is not unconfirmed.
    static func tunnelStopUnconfirmedMessage(_ outcome: StopDisconnectStatus) -> String? {
        switch outcome {
        case .failed: return tunnelStopCloseSentMessage
        case .notAsked, .unidentified: return tunnelStopCloseNotSentMessage
        case .pending, .confirmed, .nothingHeld: return nil
        }
    }

    // D5: localized AppState texts, kept out of the AppState type body.
    static var unadoptedRecordedLocationReason: String { L10n.text("location.unadoptedReason", "The helper recorded a location before this launch and cannot confirm the phone still holds it") }

    /// P0-3 (owner-approved 2026-11-29): the wait an explicit Reapply restarts after a
    /// transport change could not confirm the old connection closed. Never Ready.
    static var automaticReconnectOldConnectionText: String {
        L10n.text("autoReconnect.oldConnection", "Location uncertain — PathChanger couldn't confirm the previous connection to the phone closed, so it may still hold the last location. "
                  + "PathChanger reconnects only once that connection is confirmed closed. Press Clear to end it.")
    }

    static var automaticReconnectWaitingText: String {
        L10n.text("autoReconnect.waiting", "Connection lost — PathChanger reconnects and reapplies the location when the phone is back on Wi‑Fi or USB. "
                  + "Keep it unlocked, or press Reapply location once the tunnel is live.")
    }

    /// P0-3: recovery stopped because the old helper connection could not be confirmed
    /// closed before a transport change (P0-2).
    static var transportCloseUnconfirmedText: String {
        L10n.text("autoReconnect.transportCloseUnconfirmed", "PathChanger couldn't confirm the previous connection to the phone closed, so it stopped reconnecting rather than open a second one. "
                  + "The phone may still show the last location. Press Clear to end it, or Reapply location to try again.")
    }

    static var automaticReconnectingText: String { L10n.text("autoReconnect.reconnecting", "Reconnecting to the phone and reapplying the location…") }

    static var preparingDeviceForLocationText: String { L10n.text("status.preparingDevice", "Preparing the iPhone for location (this can take up to two minutes the first time)…") }

    static var stillPreparingDeviceForLocationText: String { L10n.text("status.stillPreparingDevice", "Still preparing the iPhone for location (this can take up to two minutes the first time). Your Move runs when it is ready.") }
}
