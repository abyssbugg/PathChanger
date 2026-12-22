//
//  DeviceStateManager.swift
//  PathChanger
//
//  Owns device discovery, selection, tunnel status and transport fallback.
//  Extracted from AppState (ARCH-002).
//
//  This is a behaviour-preserving move: the logic here came out of AppState, which is the
//  version that actually ran. The previous contents of this file were an earlier, unwired
//  decomposition that had drifted — notably it used a 0.3s tunnel debounce where AppState
//  used 2.5s to stop the connection indicator flickering, and its `checkTunneldStatus`
//  called `TunneldManager.autoStart()` on every poll. That call is deliberately not carried
//  over: it can raise an administrator prompt, and it was inert only because
//  `TunnelStartPolicy.mayElevate(for: .statusPoll)` returns false.
//

import Foundation
import Combine
import SwiftUI

/// What can reach a device right now, from live evidence only (invariant 2: lifecycle
/// is not readiness). A paired phone no live source sees is `notReachable`, whatever
/// the connection-mode setting says.
enum DeviceReachability: Equatable {
    /// A tunnel or location-helper connection to this device is running.
    case connected
    /// usbmux lists it over USB: the direct `--udid` path is available.
    case readyUSB
    /// usbmux lists it over Network: the direct `--udid` path is available over Wi-Fi.
    case readyWiFi
    /// Only mobdev2 Bonjour advertises it; usbmux does not list it.
    case onNetwork
    /// Known or paired, but no live source sees it now (typically locked or off-network).
    case notReachable

    static func of(
        device: Device,
        usbmuxUSB: Set<String>,
        usbmuxNetwork: Set<String>,
        networkAdvertised: Set<String>,
        tunnelRunning: Bool
    ) -> DeviceReachability {
        if tunnelRunning { return .connected }
        if usbmuxUSB.contains(device.id) { return .readyUSB }
        if usbmuxNetwork.contains(device.id) { return .readyWiFi }
        if networkAdvertised.contains(device.id) { return .onNetwork }
        return .notReachable
    }
}

@MainActor
final class DeviceStateManager: ObservableObject {

    // MARK: Published State

    @Published var selectedDevice: Device? {
        didSet {
            if let selectedDevice {
                lastSelectedDevice = selectedDevice
                isAutoSelectionSuppressedByForget = false
            }
        }
    }
    /// The last device record selected, kept after discovery deselects a phone that left
    /// every source, so automatic reconnect can re-select the same record (name included).
    private(set) var lastSelectedDevice: Device?
    @Published var availableDevices: [Device] = []
    @Published var isTunneldRunning: Bool = false
    @Published var connectionStatus: ConnectionStatus = .disconnected
    @Published var isUSBConnected: Bool = false
    @Published var isWiFiTransportAvailable: Bool = false
    @Published var usbDirectDeviceIds: Set<String> = []
    @Published var wifiDirectDeviceIds: Set<String> = []
    /// UDIDs mobdev2 Bonjour advertises (mirrors DeviceManager, same 3-miss hysteresis).
    @Published var networkAdvertisedDeviceIds: Set<String> = []
    /// The phone automatic reconnect waits for (AppState sets it). Transport visibility
    /// keeps refreshing for it, Bonjour included, after discovery deselected it: only the
    /// 120 s discovery browse saw it again before (PRODUCT_REQUIREMENTS §7.3).
    var awaitedReconnectDeviceID: String?

    // MARK: Owned Collaborators

    let deviceManager: DeviceManager

    // Tunnel health is monitored only by TunneldManager's own TunnelHealthMonitor,
    // which is wired to the tunnel state machine. A second monitor here had no
    // failure handler: it doubled every liveness and endpoint probe to no effect.

    // MARK: Callbacks
    //
    // Callbacks rather than direct references, so this type stays independent of the
    // simulation and error-presentation layers.

    /// Fires when the active device changes, so the simulation engine can follow it.
    var onDeviceSelected: ((Device) -> Void)?

    /// Fires when the tunnel becomes active or inactive.
    var onTunnelActiveChanged: ((Bool) -> Void)?

    /// Publishes typed transport/device changes to the location-session coordinator.
    var onLocationSessionLoss: ((LocationSessionLossEvent) -> Void)?

    // MARK: Debouncing

    private var lastTunnelStateChange: Date = .distantPast
    private var lastUSBStateChange: Date = .distantPast
    private let stateDebounceInterval: TimeInterval = 2.5

    /// Transport availability refreshes at most this often on the status poll while a
    /// device is selected or the tunnel is running: routing (`--udid` vs `--rsd`) must
    /// not act on minutes-old usbmux visibility, but the 5 s poll must not spawn a
    /// subprocess on every tick either.
    private var lastTransportRefresh: Date = .distantPast
    private let transportRefreshInterval: TimeInterval = 15

    private var cancellables = Set<AnyCancellable>()
    private var isResolvingRecoverySession = false
    private var lastObservedTunnelState: TunnelState?
    private var isAutoSelectionSuppressedByForget = false

    // MARK: Computed

    /// Whether a device is ready to receive location updates.
    var isDeviceReady: Bool {
        selectedDevice != nil && (selectedDirectTransportAvailable || isTunneldRunning)
    }

    /// Whether usbmux currently exposes the selected device over its own transport.
    ///
    /// `ConnectionType.network` devices can carry DVT directly via `--udid`; the installed
    /// reference app has been verified doing exactly this on iOS 27 with the USB cable
    /// disconnected. A RemoteXPC tunnel is an alternative, not a prerequisite.
    var selectedDirectTransportAvailable: Bool {
        guard let selectedDevice else { return false }
        switch selectedDevice.connectionType {
        case .usb:
            return usbDirectDeviceIds.contains(selectedDevice.id)
        case .wifi:
            return wifiDirectDeviceIds.contains(selectedDevice.id)
        }
    }

    /// True only when the selected device is not reachable directly through usbmux.
    var requiresTunnelForSelectedDevice: Bool {
        selectedDevice != nil && !selectedDirectTransportAvailable
    }

    /// Live reachability of `device`. A running tunnel/helper connection belongs to the
    /// selected device only, so it never marks another row connected.
    func reachability(of device: Device, tunnelRunning: Bool) -> DeviceReachability {
        DeviceReachability.of(
            device: device,
            usbmuxUSB: usbDirectDeviceIds,
            usbmuxNetwork: wifiDirectDeviceIds,
            networkAdvertised: networkAdvertisedDeviceIds,
            tunnelRunning: tunnelRunning && device.id == selectedDevice?.id
        )
    }

    // MARK: Initialization

    // Collaborators are resolved inside the body rather than as default arguments: a default
    // argument is evaluated in the caller's context, which is nonisolated, and these types
    // are main-actor isolated.
    init(
        deviceManager: DeviceManager? = nil,
        startBackgroundServices: Bool = true
    ) {
        // A DeviceManager built here follows this manager's background-services choice;
        // building it with background services on regardless spawned pymobiledevice3
        // discovery from every test AppState on each tunnel change (~4.8k pipes).
        self.deviceManager = deviceManager ?? DeviceManager(startBackgroundServices: startBackgroundServices)

        observeDeviceDiscovery()

        guard startBackgroundServices else { return }

        observeTunnelState()
        startStatusPolling()
    }

    // MARK: Setup

    private func observeDeviceDiscovery() {
        deviceManager.$devices
            .dropFirst()
            .sink { [weak self] devices in
                self?.synchronizeDiscoveredDevices(devices)
            }
            .store(in: &cancellables)
    }

    private func synchronizeDiscoveredDevices(_ discoveredDevices: [Device]) {
        var seenUDIDs = Set<String>()
        let uniqueDevices = discoveredDevices.filter { device in
            seenUDIDs.insert(device.id).inserted
        }

        availableDevices = uniqueDevices

        if let selectedDevice,
           let updated = availableDevices.first(where: { $0.id == selectedDevice.id }) {
            let transportChanged = updated.connectionType != selectedDevice.connectionType
            self.selectedDevice = updated
            onDeviceSelected?(updated)
            if transportChanged && !isResolvingRecoverySession {
                onLocationSessionLoss?(.endpointReplaced)
            }
        } else if let selectedDevice {
            self.selectedDevice = nil
            connectionStatus = .disconnected
            onLocationSessionLoss?(.selectedDeviceLost(stableDeviceID: selectedDevice.id))
        } else if !isAutoSelectionSuppressedByForget, let first = availableDevices.first {
            selectedDevice = first
            onDeviceSelected?(first)
        }

        updateUSBConnected(deviceManager.usbTransportAvailable, force: true)
        isWiFiTransportAvailable = deviceManager.wifiTransportAvailable
        usbDirectDeviceIds = deviceManager.usbDirectDeviceIds
        wifiDirectDeviceIds = deviceManager.wifiDirectDeviceIds
        networkAdvertisedDeviceIds = deviceManager.networkAdvertisedDeviceIds

        connectionStatus = selectedDevice != nil ? .connected : .disconnected
    }

    /// Only a tunnel that was running and stopped is a loss. Idle and starting are
    /// not: reporting them as lost failed the Connection chip before any tunnel
    /// existed (live 2026-11-01). Running -> error is a health loss; running ->
    /// stopping/idle is an explicit stop (Stop Tunnel, Reconnect, transport switch).
    nonisolated static func tunnelLossEvent(
        previous: TunnelState?,
        current: TunnelState
    ) -> LocationSessionLossEvent? {
        guard previous?.isActive == true, !current.isActive else { return nil }
        if case .error = current {
            return .tunnelHealthLost
        }
        return .tunnelStoppedByUser
    }

    private func observeTunnelState() {
        TunneldManager.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                let previous = self.lastObservedTunnelState
                self.lastObservedTunnelState = state
                self.updateTunnelRunning(state.isActive, force: true)

                if state.isActive, previous?.isActive != true {
                    Task { await self.refreshDevices() }
                    self.onTunnelActiveChanged?(true)
                } else if let loss = Self.tunnelLossEvent(previous: previous, current: state) {
                    self.onLocationSessionLoss?(loss)
                    self.onTunnelActiveChanged?(false)
                }
            }
            .store(in: &cancellables)
    }

    private func startStatusPolling() {
        Timer.publish(every: 5.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { await self?.checkTunneldStatus() }
            }
            .store(in: &cancellables)
    }

    // MARK: Debounced Updates

    private func updateTunnelRunning(_ newValue: Bool, force: Bool = false) {
        let now = Date()
        let shouldUpdate = force || now.timeIntervalSince(lastTunnelStateChange) >= stateDebounceInterval

        guard shouldUpdate else { return }

        if isTunneldRunning != newValue {
            isTunneldRunning = newValue
            lastTunnelStateChange = now
        }
    }

    private func updateUSBConnected(_ newValue: Bool, force: Bool = false) {
        let now = Date()
        let shouldUpdate = force || now.timeIntervalSince(lastUSBStateChange) >= stateDebounceInterval

        guard shouldUpdate else { return }

        if isUSBConnected != newValue {
            isUSBConnected = newValue
            lastUSBStateChange = now
        }
    }

    // MARK: Device Management

    /// Refresh available devices from all transports.
    func refreshDevices() async {
        await deviceManager.refreshDevices()
    }

    /// Poll tunnel and transport availability.
    func checkTunneldStatus() async {
        let tunnelManager = TunneldManager.shared
        // A connection the location helper already holds (opened by Move, or kept by
        // Preserve and Quit) is the tunnel: report it rather than "stopped".
        if !tunnelManager.isRunning, !tunnelManager.isStarting, let selectedDevice {
            await tunnelManager.adoptHelperConnectionIfPresent(
                deviceId: selectedDevice.id,
                transport: selectedDevice.connectionType == .usb ? .usb : .wifi
            )
        }
        await refreshTransportAvailabilityIfNeeded()

        updateUSBConnected(deviceManager.usbTransportAvailable, force: true)
        isWiFiTransportAvailable = deviceManager.wifiTransportAvailable
        usbDirectDeviceIds = deviceManager.usbDirectDeviceIds
        wifiDirectDeviceIds = deviceManager.wifiDirectDeviceIds
        networkAdvertisedDeviceIds = deviceManager.networkAdvertisedDeviceIds
        // Readiness follows the tunnel manager, never a bare process (invariant 2).
        updateTunnelRunning(tunnelManager.isRunning)

        if tunnelManager.isRunning {
            updateTunnelRunning(true, force: true)
        } else if case .error = tunnelManager.state {
            // The process list can be stale for a short period after failure. Honor the
            // authoritative manager error state so UI readiness does not stick "connected".
            updateTunnelRunning(false, force: true)
        }
    }

    /// Refresh usbmux and, when it can change what is shown, mobdev2 Bonjour visibility,
    /// when it is actionable and not too recent.
    ///
    /// The `--udid` vs `--rsd` routing decision reads `usbDirectDeviceIds` /
    /// `wifiDirectDeviceIds`, and the device chrome's reachability words read those plus
    /// `networkAdvertisedDeviceIds`, so they share this cadence (one clock, one miss
    /// threshold); the browse runs only when `shouldBrowseBonjour` says its result is used.
    /// Visibility is refreshed only while a device is selected, the tunnel is running or
    /// automatic reconnect awaits a phone, and never more often than `transportRefreshInterval`.
    /// `now` is injectable so tests can cross the interval without sleeping.
    func refreshTransportAvailabilityIfNeeded(now: Date = Date()) async {
        let shouldRefresh = (selectedDevice != nil || isTunneldRunning || awaitedReconnectDeviceID != nil)
            && now.timeIntervalSince(lastTransportRefresh) >= transportRefreshInterval

        guard shouldRefresh else { return }

        // Stamped before the await so an interleaved poll tick cannot double-spawn.
        lastTransportRefresh = now
        // With nothing selected, the browse serves the phone automatic reconnect awaits.
        let selectedDeviceID = selectedDevice?.id ?? awaitedReconnectDeviceID
        let tunnelRunning = isTunneldRunning
        await deviceManager.refreshTransportAvailability(browseBonjour: { usbmuxUSB, usbmuxNetwork in
            let browse = Self.shouldBrowseBonjour(
                selectedDeviceID: selectedDeviceID,
                tunnelRunning: tunnelRunning,
                usbmuxUSB: usbmuxUSB,
                usbmuxNetwork: usbmuxNetwork
            )
            let served = browse ? selectedDeviceID : nil
            // The gate reopens for this device: its Bonjour entry aged only on the 120 s
            // discovery browse while the gate was closed, so this browse decides it rather
            // than counting one miss (review 2026-11-01 v3).
            if let served, served != bonjourBrowseServedDeviceID {
                deviceManager.letTheNextBrowseDecide(served)
            }
            bonjourBrowseServedDeviceID = served
            return browse
        })
    }

    /// The selected device the previous transport refresh browsed Bonjour for; nil when
    /// that refresh skipped the browse.
    private var bonjourBrowseServedDeviceID: String?

    /// Whether this refresh's Bonjour browse can change the selected device's chip.
    ///
    /// The gate serves the selected device: its chip reads the Bonjour set only when it is
    /// not connected and usbmux does not list it, so outside that case the browse (a
    /// managed-runtime Python process, a ~5 s mDNS browse and a lockdown handshake with
    /// every advertised device on the LAN) is skipped. The other rows in the device menu
    /// read the same set, but refresh on the 120 s discovery browse, which is not gated.
    /// The usbmux sets passed in are the ones this refresh just applied.
    nonisolated static func shouldBrowseBonjour(
        selectedDeviceID: String?, tunnelRunning: Bool,
        usbmuxUSB: Set<String>, usbmuxNetwork: Set<String>
    ) -> Bool {
        guard let selectedDeviceID, !tunnelRunning else { return false }
        return !usbmuxUSB.contains(selectedDeviceID) && !usbmuxNetwork.contains(selectedDeviceID)
    }

    /// Recovery attempts made over the Preferred Connection before the alternate is tried
    /// (PRODUCT_REQUIREMENTS §7.4).
    nonisolated static let preferredRecoveryAttempts = 3

    /// The transport recovery attempt `attempt` (1-based) asks the helper for: the
    /// Preferred Connection for the first `preferredRecoveryAttempts`, then the alternate.
    /// It reads the preference only, never discovery (P0-3).
    nonisolated static func recoveryTransport(attempt: Int, preferred: LocationTransport) -> LocationTransport {
        guard attempt > preferredRecoveryAttempts else { return preferred }
        switch preferred {
        case .usb: return .wifi
        case .wifi: return .usb
        }
    }

    /// Resolves the same stable device for recovery attempt `attempt` and advances the
    /// generation. The transport follows the Preferred Connection and its order
    /// (`recoveryTransport`), never which discovery source happens to list the phone.
    func establishRecoverySession(
        previous: LocationSessionIdentity,
        attempt: Int
    ) async throws -> LocationSessionIdentity {
        isResolvingRecoverySession = true
        defer { isResolvingRecoverySession = false }
        await refreshDevices()

        // Discovery may have dropped the row of a phone that left every source; the
        // record it was selected with still names it (automatic reconnect, §7.3).
        let remembered = lastSelectedDevice.flatMap { $0.id == previous.stableDeviceID ? $0 : nil }
        guard let device = availableDevices.first(where: { $0.id == previous.stableDeviceID }) ?? remembered else {
            throw DeviceError.deviceNotFound
        }

        // A CHOICE, not a claim: this is the connection key the recovery session asks
        // the helper for. What the phone is actually reached over is measured by the
        // helper and arrives only on the next receipt (`measuredTransport`, P0-1); the
        // GUI's transport truth reads that, never this value.
        //
        // P0-3 (PRODUCT_REQUIREMENTS §7.4): the Preferred Connection first, then the
        // alternate. Discovery only gates whether an attempt is worth making; it never
        // picks the transport. The preference itself is never rewritten here.
        let preferred = deviceManager.helperConnectTransport(for: device.id)
        let transport = Self.recoveryTransport(attempt: attempt, preferred: preferred)
        // The helper's own open connection to this phone is a measurement too: lane 5
        // reaches a phone at a rotating address that no usbmux or mobdev2 list shows
        // (live 2026-11-03). It gates the attempt only; it never picks the transport.
        let helperConnectionOpen = isTunneldRunning
            && TunneldManager.shared.tunnelInfo.map { $0.isUsable && $0.deviceId == device.id } == true
        let seenByAnySource = usbDirectDeviceIds.contains(device.id)
            || wifiDirectDeviceIds.contains(device.id)
            || networkAdvertisedDeviceIds.contains(device.id)
            || helperConnectionOpen
        guard seenByAnySource else {
            throw DeviceError.connectionFailed("No discovery source sees the phone")
        }
        if transport != preferred {
            // The alternate needs a route usbmux lists. With USB preferred that is the
            // usbmux Network route only: a Bonjour-only sighting would need the mobdev2
            // or pairing lanes, which USB mode never uses. With Wi-Fi preferred it is a
            // cable. Recovery never pairs.
            let alternateListed = transport == .wifi
                ? wifiDirectDeviceIds.contains(device.id)
                : usbDirectDeviceIds.contains(device.id)
            guard alternateListed else {
                throw DeviceError.connectionFailed("The alternate connection is unavailable")
            }
        }

        self.selectedDevice = Device(
            id: device.id,
            displayName: device.displayName,
            connectionType: transport == .usb ? .usb : .wifi,
            productType: device.productType,
            productVersion: device.productVersion,
            deviceName: device.deviceName
        )
        onDeviceSelected?(self.selectedDevice!)

        // The endpoint class is the provider's to state: the location helper picks its
        // own lane (userspace RSD first, usbmux direct as fallback). A class guessed here
        // from usbmux visibility rejected every recovery reapply (review 2026-11-01).
        return LocationSessionIdentity(
            stableDeviceID: previous.stableDeviceID,
            transport: transport,
            endpointClass: .unresolved,
            generation: previous.generation &+ 1
        )
    }

    /// Make a device active.
    func selectDevice(_ device: Device) {
        selectedDevice = device
        onDeviceSelected?(device)
        connectionStatus = .connected
    }

    /// Report that the connection was lost, starting the recovery cycle: the connection
    /// reads disconnected at once, and exactly one loss event is reported. The recovery
    /// coordinator owns everything after that (Part C S2, F13: a second, asynchronous
    /// loss event from the old reconnect loop could land inside a recovery burst and drop
    /// its pending request).
    func connectionLost() {
        if connectionStatus != .disconnected {
            connectionStatus = .disconnected
        }
        if let stableDeviceID = selectedDevice?.id {
            onLocationSessionLoss?(.selectedDeviceLost(stableDeviceID: stableDeviceID))
        }
    }
    /// Explicitly forget the current selection: reset connection status and suppress
    /// automatic re-selection on subsequent discovery polls until the user picks a device.
    func forgetSelection() {
        isAutoSelectionSuppressedByForget = true
        selectedDevice = nil
        connectionStatus = .disconnected
    }
}

#if DEBUG
extension AppState {
    /// Captures and restores the process-wide singleton callbacks touched by
    /// `wireSharedServiceCallbacks: true` so global-wiring tests leave no cross-test state.
    static func preservingSharedServiceCallbacks(_ body: () -> Void) {
        let previousTransport = PersistentLocationBridge.shared.connectTransportProvider
        let previousReplaced = PersistentLocationBridge.shared.onReplacedHelperLocationEnded
        let previousHelperReplaced = TunneldManager.shared.onHelperConnectionReplaced
        let previousCandidates = TunneldManager.shared.candidateDeviceIDs
        defer {
            PersistentLocationBridge.shared.connectTransportProvider = previousTransport
            PersistentLocationBridge.shared.onReplacedHelperLocationEnded = previousReplaced
            TunneldManager.shared.onHelperConnectionReplaced = previousHelperReplaced
            TunneldManager.shared.candidateDeviceIDs = previousCandidates
        }
        body()
    }
}
#endif

// MARK: - Connection Status (moved from PathChangerApp.swift)

enum ConnectionStatus {
    case disconnected
    case connecting
    case connected
    case error

    var color: Color {
        switch self {
        case .disconnected: return .gray
        case .connecting: return .yellow
        case .connected: return .green
        case .error: return .red
        }
    }

    var text: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting..."
        case .connected: return "Connected"
        case .error: return "Error"
        }
    }
}
