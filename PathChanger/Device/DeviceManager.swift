//
//  DeviceManager.swift
//  PathChanger
//
//  Device discovery, connection management, and session control
//

import Foundation
import Combine

// MARK: - Device Cache (PERF-003)

/// A thread-safe cache for device information with automatic TTL management.
///
/// `DeviceCache` provides efficient storage and retrieval of device information
/// to minimize expensive device discovery operations. It uses time-to-live (TTL)
/// values to automatically invalidate stale entries.
///
/// ## Overview
///
/// The device cache improves performance by:
/// - Caching device information after discovery
/// - Tracking cache hit/miss statistics
/// - Automatically evicting expired entries
/// - Limiting maximum cache size
///
/// ## Usage
///
/// ```swift
/// let cache = DeviceCache()
///
/// // Cache a device
/// await cache.cacheDevice(device, source: .usb)
///
/// // Retrieve cached device
/// if let cachedDevice = await cache.getCachedDevice(udid: device.id) {
///     print("Cache hit: \(cachedDevice.name)")
/// }
///
/// // Check if full discovery is needed
/// if await cache.needsFullDiscovery() {
///     // Perform expensive device discovery
/// }
/// ```
///
/// ## Configuration
///
/// Use ``CacheConfig`` to customize TTL and capacity:
///
/// ```swift
/// let config = DeviceCache.CacheConfig(
///     deviceInfoTTL: 120.0,  // 2 minutes
///     deviceListTTL: 60.0,   // 1 minute
///     maxEntries: 100
/// )
/// let cache = DeviceCache(config: config)
/// ```
///
/// ## Statistics
///
/// Track cache performance with built-in statistics:
///
/// ```swift
/// let summary = await cache.getStatsSummary()
/// print(summary)
/// // Discovery Stats:
/// // - Total discoveries: 42
/// // - Cache hit rate: 87.5%
/// // - Average discovery time: 0.35s
/// ```
actor DeviceCache {
    /// Cached device entry with timestamp
    struct CachedDevice {
        let device: Device
        let cachedAt: Date
        let source: CacheSource
    }

    enum CacheSource: String {
        case usb = "USB"
        case tunnel = "Tunnel"
        case lockdown = "Lockdown"
    }

    /// Cache TTL configuration
    struct CacheConfig {
        /// Time-to-live for cached device info (default: 60 seconds)
        let deviceInfoTTL: TimeInterval
        /// Time-to-live for device list (default: 30 seconds)
        let deviceListTTL: TimeInterval
        /// Maximum cache entries
        let maxEntries: Int

        static let `default` = CacheConfig(
            deviceInfoTTL: 60.0,
            deviceListTTL: 30.0,
            maxEntries: 50
        )
    }

    private var cache: [String: CachedDevice] = [:]
    private var lastDiscoveryTime: Date?
    private let config: CacheConfig

    // MARK: - Discovery Statistics
    private(set) var stats = DiscoveryStats()

    struct DiscoveryStats {
        var totalDiscoveries: Int = 0
        var cacheHits: Int = 0
        var cacheMisses: Int = 0
        var averageDiscoveryTime: TimeInterval = 0
        private var discoveryTimes: [TimeInterval] = []

        var hitRate: Double {
            let total = cacheHits + cacheMisses
            return total > 0 ? Double(cacheHits) / Double(total) : 0
        }

        mutating func recordDiscovery(duration: TimeInterval) {
            totalDiscoveries += 1
            discoveryTimes.append(duration)
            // Keep last 100 measurements
            if discoveryTimes.count > 100 {
                discoveryTimes.removeFirst()
            }
            averageDiscoveryTime = discoveryTimes.reduce(0, +) / Double(discoveryTimes.count)
        }

        mutating func recordHit() { cacheHits += 1 }
        mutating func recordMiss() { cacheMisses += 1 }
    }

    init(config: CacheConfig = .default) {
        self.config = config
    }

    // MARK: - Cache Operations

    /// Get cached device if valid
    func getCachedDevice(udid: String) -> Device? {
        guard let entry = cache[udid] else {
            stats.recordMiss()
            return nil
        }

        let age = Date().timeIntervalSince(entry.cachedAt)
        if age < config.deviceInfoTTL {
            stats.recordHit()
            return entry.device
        }

        // Expired
        cache.removeValue(forKey: udid)
        stats.recordMiss()
        return nil
    }

    /// Cache device information
    func cacheDevice(_ device: Device, source: CacheSource) {
        // Enforce max entries
        if cache.count >= config.maxEntries {
            evictOldestEntry()
        }

        cache[device.id] = CachedDevice(
            device: device,
            cachedAt: Date(),
            source: source
        )
    }

    /// Check if full discovery is needed based on TTL
    func needsFullDiscovery() -> Bool {
        guard let lastTime = lastDiscoveryTime else { return true }
        return Date().timeIntervalSince(lastTime) >= config.deviceListTTL
    }

    /// Mark discovery completed
    func markDiscoveryComplete() {
        lastDiscoveryTime = Date()
    }

    /// Record a discovery operation with its duration
    func recordDiscoveryDuration(_ duration: TimeInterval) {
        stats.recordDiscovery(duration: duration)
    }

    /// Invalidate specific device cache
    func invalidate(udid: String) {
        cache.removeValue(forKey: udid)
    }

    /// Invalidate all cache entries
    func invalidateAll() {
        cache.removeAll()
        lastDiscoveryTime = nil
    }

    /// Get all cached devices (for incremental updates)
    func getAllCachedDevices() -> [Device] {
        let now = Date()
        return cache.values
            .filter { now.timeIntervalSince($0.cachedAt) < config.deviceInfoTTL }
            .map { $0.device }
    }

    /// Get cache statistics summary
    func getStatsSummary() -> String {
        """
        Discovery Stats:
        - Total discoveries: \(stats.totalDiscoveries)
        - Cache hit rate: \(String(format: "%.1f%%", stats.hitRate * 100))
        - Average discovery time: \(String(format: "%.2fs", stats.averageDiscoveryTime))
        - Cache entries: \(cache.count)/\(config.maxEntries)
        """
    }

    private func evictOldestEntry() {
        guard let oldest = cache.min(by: { $0.value.cachedAt < $1.value.cachedAt }) else { return }
        cache.removeValue(forKey: oldest.key)
    }
}

// MARK: - Device Error Types

/// Error types for device operations
enum DeviceError: Error, LocalizedError {
    case deviceNotFound
    case connectionFailed(String)
    case tunneldNotRunning
    case developerModeDisabled
    case commandFailed(String)
    case timeout
    case pairingRequired
    case trustRequired

    var errorDescription: String? {
        switch self {
        case .deviceNotFound:
            return "No iOS device found. Connect a device via USB or ensure it's on the same Wi-Fi network."
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .tunneldNotRunning:
            return "Tunnel is not running. Start it from PathChanger."
        case .developerModeDisabled:
            return "Developer Mode is not enabled. Go to Settings > Privacy & Security > Developer Mode on your device."
        case .commandFailed(let reason):
            return "Command failed: \(reason)"
        case .timeout:
            return "Connection timed out. Check that the device is reachable."
        case .pairingRequired:
            return "Device needs to be paired. Connect via USB first."
        case .trustRequired:
            return "Trust this computer on your device when prompted."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .tunneldNotRunning:
            return "Open PathChanger Settings and choose Start Tunnel."
        case .developerModeDisabled:
            return "1. Open Settings on your iPhone\n2. Go to Privacy & Security\n3. Scroll down and tap Developer Mode\n4. Enable Developer Mode and restart"
        case .pairingRequired, .trustRequired:
            return "1. Connect your device via USB cable\n2. Unlock your device\n3. Tap 'Trust' when prompted\n4. Enter your device passcode"
        default:
            return nil
        }
    }
}

// MARK: - Device Connection State

/// Connection state for a device
enum DeviceConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var statusText: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting..."
        case .connected: return "Connected"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    var statusColor: String {
        switch self {
        case .disconnected: return "gray"
        case .connecting: return "orange"
        case .connected: return "green"
        case .error: return "red"
        }
    }
}

// MARK: - Session Controller

/// Manages an active session with a device
actor SessionController {
    private var device: Device?
    private var isActive: Bool = false
    private var lastHeartbeat: Date?
    private let heartbeatInterval: TimeInterval = 5.0

    func startSession(with device: Device) async throws {
        self.device = device
        self.isActive = true
        self.lastHeartbeat = Date()
    }

    func endSession() {
        self.device = nil
        self.isActive = false
        self.lastHeartbeat = nil
    }

    func heartbeat() -> Bool {
        guard isActive else { return false }
        lastHeartbeat = Date()
        return true
    }

    func isSessionValid() -> Bool {
        guard isActive, let lastBeat = lastHeartbeat else { return false }
        return Date().timeIntervalSince(lastBeat) < heartbeatInterval * 2
    }

    var currentDevice: Device? {
        return device
    }
}

// MARK: - Device Manager

/// Manages iOS device discovery, connections, and session control.
///
/// `DeviceManager` is the primary interface for discovering and managing
/// iOS device connections using pymobiledevice3. It supports both USB and
/// WiFi connections with automatic device discovery and caching.
///
/// ## Overview
///
/// The device manager provides:
/// - **Device discovery**: Automatic USB and WiFi device detection
/// - **Connection management**: Track device connection states
/// - **Tunnel management**: Monitor and manage secure tunnels for capability-compatible iOS
/// - **Caching**: Efficient device info caching to minimize discovery overhead
///
/// ## Getting Started
///
/// Create a device manager and observe its published properties:
///
/// ```swift
/// @StateObject private var deviceManager = DeviceManager()
///
/// var body: some View {
///     List(deviceManager.devices) { device in
///         DeviceRow(device: device)
///             .onTapGesture {
///                 deviceManager.selectDevice(device)
///             }
///     }
///     .task {
///         await deviceManager.refreshDevices()
///     }
/// }
/// ```
///
/// ## Connection Modes
///
/// The user chooses one of two connection modes (owner decision 2026-11-06); there is
/// no automatic failover between them:
///
/// | Mode | Description |
/// |------|-------------|
/// | USB Only | Only discover USB-connected devices |
/// | WiFi Only | Only discover WiFi-connected devices |
///
/// ```swift
/// deviceManager.connectionMode = .usb
/// await deviceManager.refreshDevices()
/// ```
///
/// ## Cache Management
///
/// Access cache statistics and manage cache lifecycle:
///
/// ```swift
/// // Get cache statistics
/// let stats = await deviceManager.getCacheStatistics()
/// print(stats)
///
/// // Invalidate cache when device state changes
/// await deviceManager.invalidateDeviceCache(udid: device.id)
/// ```
///
/// ## Thread Safety
///
/// `DeviceManager` is marked `@MainActor` for safe SwiftUI integration.
/// All published properties update on the main thread.
///
/// ## Topics
///
/// ### Published State
///
/// - ``devices``
/// - ``selectedDevice``
/// - ``connectionState``
/// - ``isScanning``
/// - ``lastError``
/// - ``connectionMode``
///
/// ### Device Discovery
///
/// - ``refreshDevices()``
///
/// ### Cache Management
///
/// - ``getCacheStatistics()``
/// - ``invalidateDeviceCache(udid:)``
/// - ``invalidateAllDeviceCache()``
@MainActor
class DeviceManager: ObservableObject {
    // MARK: Published Properties
    @Published var devices: [Device] = []
    @Published var selectedDevice: Device?
    @Published var connectionState: DeviceConnectionState = .disconnected
    @Published var isScanning: Bool = false
    @Published var lastError: DeviceError?
    @Published var connectionMode: ConnectionMode = .wifi
    /// True when usbmux reports a USB attachment. Independent of tunnel state.
    @Published private(set) var usbTransportAvailable: Bool = false
    /// True when usbmux reports a Network/Wi-Fi attachment. Independent of tunnel state.
    @Published private(set) var wifiTransportAvailable: Bool = false
    /// Exact UDIDs currently reported on each direct usbmux transport.
    @Published private(set) var usbDirectDeviceIds: Set<String> = []
    @Published private(set) var wifiDirectDeviceIds: Set<String> = []
    /// UDIDs mobdev2 Bonjour advertised, each held through fewer than
    /// `transportMissThreshold` browses in a row that did not see it.
    @Published private(set) var networkAdvertisedDeviceIds: Set<String> = []

    private var usbTransportMisses: Int = 0
    private var wifiTransportMisses: Int = 0
    /// Consecutive browses that missed each retained UDID. Per device, not per set:
    /// Bonjour sees the whole LAN, so a run that sees only another phone is a miss for ours.
    private var networkAdvertisedMisses: [String: Int] = [:]
    /// Retained UDIDs the next Bonjour observation decides outright (`letTheNextBrowseDecide`).
    private var networkAdvertisedAwaitingFreshObservation: Set<String> = []
    /// The Bonjour browse in flight, joined by any overlapping caller so one browse is
    /// one observation (the 120 s discovery and the 15 s transport refresh can overlap).
    private var mobdev2BrowseInFlight: Task<[Device], Never>?
    private let transportMissThreshold: Int = 3

    // MARK: Connection Mode
    /// USB or Wi-Fi, chosen by the user (owner decision 2026-11-06). The raw values are
    /// the stored ones earlier builds wrote, so a saved choice stays readable.
    enum ConnectionMode: String, CaseIterable {
        case usb = "USB Only"
        case wifi = "WiFi Only"

        /// The tunnel mode this connection mode sets; the two settings always agree.
        var tunnelMode: TunnelMode {
            switch self {
            case .usb: return .usb
            case .wifi: return .wifi
            }
        }
    }

    // MARK: Device Cache (PERF-003)
    private let deviceCache = DeviceCache()

    lazy var preparationService = DevicePreparationService(records: .standard()) { [weak self] arguments, timeout in
        guard let self else {
            throw DeviceError.commandFailed("Device manager is unavailable")
        }
        return try await self.runPython(arguments: arguments, timeout: timeout)
    }

    // MARK: Private Properties
    private let sessionController = SessionController()
    private var startupTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var autoRefreshGeneration: UInt64 = 0
    private var scheduledAutoRefreshInterval: TimeInterval?
    private var latestRefreshGeneration: UInt64 = 0
    private var autoRefreshEnabled: Bool = true
    private let autoRefreshSleeper: any RecoverySleeping
    private let discoveryAdvertCoordinator: DeviceDiscoveryAdvertCoordinator

    private struct DiscoveryAttempt {
        let devices: [Device]
        let errorMessage: String?

        var succeeded: Bool { errorMessage == nil }
    }

    // MARK: Tool Paths - Now unified to pymobiledevice3
    private var python3Path: String { PythonPathResolver.path }

    /// Runs a read-only process-listing command (executable, arguments) and returns
    /// its stdout. Injectable so tunnel-status tests never spawn processes.
    lazy var processListing: (_ executable: String, _ arguments: [String]) async throws -> String = { [weak self] executable, arguments in
        guard let self else {
            throw DeviceError.commandFailed("Device manager is unavailable")
        }
        return try await self.runCommand(executable, arguments: arguments)
    }

    /// The bounded subprocess boundary every python/command probe runs through
    /// (F-08): separate stdout/stderr pipes, a hard deadline with SIGTERM→SIGKILL,
    /// a 1 MB streaming cap, and an explicit exit status. Injectable so tests never
    /// spawn the managed runtime; production uses `BoundedProcessRunner`.
    var subprocessRunner: (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async -> BoundedSeparatedProcessResult = { executable, arguments, timeout in
        await BoundedProcessRunner(timeout: timeout)
            .runSeparatingStreams(executable: executable, arguments: arguments)
    }

    /// The device a helper connection is currently holding, or nil. A held connection is
    /// live evidence the phone is there, so discovery keeps its row through a successful
    /// poll that no other source answered (an idle Wi-Fi phone drops out of usbmux and
    /// Bonjour for seconds to minutes). AppState wires this to `TunneldManager`; the
    /// default yields nil, which leaves discovery exactly as it was.
    var heldConnectionDeviceIdProvider: () -> String? = { nil }

    // MARK: Tunnel State Observation (Task 31: Cache Race Condition Fix)
    private var tunnelStateObserver: AnyCancellable?

    /// Where the connection mode is stored (`AppPreferences.store`
    /// unless injected), so tests never write the app's own preferences domain.
    let settings: UserDefaults

    // MARK: Initialization
    init(
        startBackgroundServices: Bool = true,
        settings: UserDefaults = AppPreferences.store,
        autoRefreshSleeper: any RecoverySleeping = TaskRecoverySleeper(),
        discoveryAdvertBrowser: (any RemotePairingAdvertBrowsing)? = nil,
        discoveryBrowseRestartSleeper: any RecoverySleeping = TaskRecoverySleeper(),
        discoveryNow: @escaping () -> Date = Date.init
    ) {
        self.settings = settings
        self.autoRefreshSleeper = autoRefreshSleeper
        let browser = discoveryAdvertBrowser
            ?? ((startBackgroundServices && AppRuntimeEnvironment.allowsAutomaticStartup)
                ? NetworkRemotePairingAdvertBrowser()
                : nil)
        self.discoveryAdvertCoordinator = DeviceDiscoveryAdvertCoordinator(
            browser: browser,
            restartSleeper: discoveryBrowseRestartSleeper,
            now: discoveryNow
        )
        if let saved = Self.loadConnectionMode(from: settings) {
            connectionMode = saved
        }
        guard startBackgroundServices else { return }
        setupTunnelStateObserver()
        startupTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshDevices()
            guard !Task.isCancelled, self.autoRefreshEnabled else { return }
            self.startAutoRefresh()
        }
    }

    /// The stored connection mode, read only after the connection settings migration
    /// has rewritten both stored settings to one transport.
    static func loadConnectionMode(from settings: UserDefaults) -> ConnectionMode? {
        ConnectionSettingsMigration.prepare(settings)
        return settings.string(forKey: ConnectionSettingsMigration.connectionModeKey)
            .flatMap(ConnectionMode.init(rawValue:))
    }

    /// Whether live usbmux reports the device over USB or Network — exactly when
    /// the direct `--udid` DVT path is available (see LocationConnectionArguments.make).
    func isDirectlyReachable(_ udid: String) -> Bool {
        usbDirectDeviceIds.contains(udid) || wifiDirectDeviceIds.contains(udid)
    }

    // MARK: - Tunnel State Observer (Task 31)
    /// Observes tunnel state changes to invalidate device cache when tunnel disconnects.
    /// This prevents serving stale cached data after device disconnection.
    private func setupTunnelStateObserver() {
        tunnelStateObserver = TunneldManager.shared.$state
            .dropFirst() // Skip initial value
            .sink { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }

                    // Invalidate cache when tunnel transitions to idle/error state
                    switch newState {
                    case .idle, .error:
                        Logger.info("🔄 Tunnel disconnected - invalidating device cache", category: .device)
                        await self.deviceCache.invalidateAll()
                        // Do not clear the selected device merely because an optional
                        // RemoteXPC tunnel stopped. usbmux may still expose the same phone
                        // directly over USB or Network/Wi-Fi. Refreshing below reconciles
                        // the real transports and only drops a device that actually vanished.
                        await self.refreshDevices()
                    case .running:
                        // Tunnel connected - trigger a fresh device discovery
                        Logger.info("🔄 Tunnel connected - refreshing devices", category: .device)
                        await self.refreshDevices()
                    default:
                        break
                    }
                }
            }
    }

    deinit {
        startupTask?.cancel()
        refreshTask?.cancel()
        tunnelStateObserver?.cancel()
    }

    // MARK: Auto Refresh
    /// Internal (not private) so tests can start the loop without the discovery
    /// `Task` the background-services init schedules — the retain-cycle test needs
    /// a manager whose only strong reference is the test's own.
    ///
    /// F-24: the stored `refreshTask` must not capture `self` strongly —
    /// self → task → self is a permanent leak, since the loop only ends on
    /// cancellation. `self` is consulted weakly on every iteration and never held
    /// across the sleep, so deallocation proceeds as soon as the last
    /// external reference drops (deinit cancels the task).
    func startAutoRefresh() {
        autoRefreshEnabled = true
        scheduleAutoRefreshLoop()
        updateDiscoveryAdvertBrowsing()
    }

    func stopAutoRefresh() {
        autoRefreshEnabled = false
        autoRefreshGeneration &+= 1
        scheduledAutoRefreshInterval = nil
        startupTask?.cancel()
        startupTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        discoveryAdvertCoordinator.stopAll()
    }

    // MARK: Wi-Fi Preparation

    /// Bootstrap a trusted USB device for repeatable Network/Wi-Fi discovery.
    func prepareWiFi(for device: Device) async throws {
        guard DevicePreparationPlanner.canPrepareWiFi(
            deviceId: device.id,
            usbDeviceIds: usbDirectDeviceIds
        ) else {
            throw DeviceError.connectionFailed(
                "Connect the trusted device by USB once to prepare Wi-Fi pairing."
            )
        }

        try await preparationService.prepareWiFi(deviceId: device.id)
        settings.set(device.id, forKey: "lastPreparedDeviceUDID")

        await refreshTransportAvailability()
        await refreshDevices()
    }

    // MARK: Cache Management (PERF-003)

    /// Get device cache statistics summary
    func getCacheStatistics() async -> String {
        await deviceCache.getStatsSummary()
    }

    /// Invalidate cache for a specific device
    func invalidateDeviceCache(udid: String) async {
        await deviceCache.invalidate(udid: udid)
    }

    /// Invalidate all cached device information
    func invalidateAllDeviceCache() async {
        await deviceCache.invalidateAll()
    }

    // MARK: Device Discovery - Unified pymobiledevice3
    func refreshDevices() async {
        latestRefreshGeneration &+= 1
        let refreshGeneration = latestRefreshGeneration
        isScanning = true
        let startTime = Date()
        defer {
            if refreshGeneration == latestRefreshGeneration {
                isScanning = false
            }
            reconcileFastDiscovery()
            // Record discovery statistics (PERF-003)
            let duration = Date().timeIntervalSince(startTime)
            Task {
                await deviceCache.recordDiscoveryDuration(duration)
                await deviceCache.markDiscoveryComplete()
                Logger.debug("Device discovery completed in \(String(format: "%.2f", duration))s", category: .device)
            }
        }

        // Discover devices from multiple sources in parallel
        async let usbDevicesTask = discoverUSBDevices()
        async let mobdev2DevicesTask = discoverMobdev2Devices()

        let usbAttempt = await usbDevicesTask
        let mobdev2Devices = await mobdev2DevicesTask
        let knownWiFiDevices = discoverKnownRemotePairingDevices()
        recordKnownPairingRecordDevices(knownWiFiDevices)

        let discoveredDevices = mergeDiscoverySources(
            knownWiFiDevices: knownWiFiDevices,
            mobdev2Devices: mobdev2Devices,
            usbmuxDevices: usbAttempt.devices,
            mode: connectionMode,
            heldConnectionDeviceId: heldConnectionDeviceIdProvider()
        )
        let rawDeviceCount = knownWiFiDevices.count
            + mobdev2Devices.count
            + usbAttempt.devices.count
        Logger.debug(
            "Device discovery collapsed \(rawDeviceCount) raw entries to \(discoveredDevices.count) canonical device(s)",
            category: .device
        )

        guard !Task.isCancelled else { return }
        commitDiscoverySnapshot(
            discoveredDevices,
            scanSucceeded: usbAttempt.succeeded,
            generation: refreshGeneration,
            latestGeneration: latestRefreshGeneration,
            errorMessage: usbAttempt.errorMessage
        )
    }

    private func commitDiscoverySnapshot(
        _ discoveredDevices: [Device],
        scanSucceeded: Bool,
        generation: UInt64,
        latestGeneration: UInt64,
        errorMessage: String?
    ) {
        guard generation == latestGeneration else {
            Logger.debug(
                "Ignoring stale device refresh generation \(generation); latest is \(latestGeneration)",
                category: .device
            )
            return
        }
        guard scanSucceeded else {
            lastError = .commandFailed(errorMessage ?? "Device discovery failed")
            return
        }

        let currentIds = Set(devices.map { $0.id })
        let newIds = Set(discoveredDevices.map { $0.id })

        if currentIds != newIds || devices.isEmpty {
            devices = discoveredDevices
        } else {
            for (index, device) in devices.enumerated() {
                if let updated = discoveredDevices.first(where: { $0.id == device.id }) {
                    devices[index] = updated
                }
            }
        }

        if let selected = selectedDevice {
            if !devices.contains(where: { $0.id == selected.id }) {
                selectedDevice = devices.first
                connectionState = .disconnected
            }
        } else if selectedDevice == nil && !devices.isEmpty {
            selectedDevice = devices.first
        }

        lastError = nil
        reconcileFastDiscovery()
    }

    #if DEBUG
    func commitDiscoverySnapshotForTesting(
        _ discoveredDevices: [Device],
        scanSucceeded: Bool,
        generation: UInt64,
        latestGeneration: UInt64,
        errorMessage: String?
    ) {
        commitDiscoverySnapshot(
            discoveredDevices,
            scanSucceeded: scanSucceeded,
            generation: generation,
            latestGeneration: latestGeneration,
            errorMessage: errorMessage
        )
    }
    #endif

    private func mergeDiscoverySources(
        knownWiFiDevices: [Device],
        mobdev2Devices: [Device],
        usbmuxDevices: [Device],
        mode: ConnectionMode,
        heldConnectionDeviceId: String? = nil
    ) -> [Device] {
        let directUSBDevices = usbmuxDevices.filter { $0.connectionType == .usb }
        let directNetworkDevices = usbmuxDevices.filter { $0.connectionType == .wifi }
        var liveDeviceIds = Set(
            (mobdev2Devices + usbmuxDevices).map(\.id)
        )
        // A held helper connection is live evidence for exactly one id. It only
        // corroborates a pairing record that a source already offers; it never adds a row.
        if let heldConnectionDeviceId, !heldConnectionDeviceId.isEmpty {
            liveDeviceIds.insert(heldConnectionDeviceId)
        }
        let corroboratedKnownWiFiDevices = knownWiFiDevices.filter {
            liveDeviceIds.contains($0.id)
        }
        let rankedSources: [[Device]]
        switch mode {
        case .usb:
            rankedSources = [directUSBDevices]
        case .wifi:
            rankedSources = [
                corroboratedKnownWiFiDevices,
                mobdev2Devices,
                directNetworkDevices,
            ]
        }

        var devicesById: [String: Device] = [:]
        var firstSeenIds: [String] = []
        for source in rankedSources {
            for device in source {
                if let existing = devicesById[device.id] {
                    devicesById[device.id] = mergeDevice(device, with: existing)
                } else {
                    firstSeenIds.append(device.id)
                    devicesById[device.id] = device
                }
            }
        }

        let rankedDevices = firstSeenIds.compactMap { devicesById[$0] }
        return deduplicatePhysicalDevices(rankedDevices)
    }

    #if DEBUG
    /// With no explicit `heldConnectionDeviceId` the seam reads the provider, as
    /// `refreshDevices()` does, so tests that set only the provider exercise the fold.
    func mergedDiscoverySourcesForTesting(
        knownWiFiDevices: [Device],
        mobdev2Devices: [Device],
        usbmuxDevices: [Device],
        mode: ConnectionMode,
        heldConnectionDeviceId: String? = nil
    ) -> [Device] {
        mergeDiscoverySources(
            knownWiFiDevices: knownWiFiDevices,
            mobdev2Devices: mobdev2Devices,
            usbmuxDevices: usbmuxDevices,
            mode: mode,
            heldConnectionDeviceId: heldConnectionDeviceId ?? heldConnectionDeviceIdProvider()
        )
    }
    #endif

    /// Collapse multiple discovery identifiers (UDID + IPv4/IPv6 endpoint IDs) that
    /// represent the same physical phone into one canonical device record.
    private func deduplicatePhysicalDevices(_ devices: [Device]) -> [Device] {
        guard !devices.isEmpty else { return [] }

        let udidDevices = devices.filter { ArgumentSanitizer.isValidDeviceUDID($0.id) }
        var udidsByFingerprint: [String: Set<String>] = [:]
        for device in udidDevices {
            guard let fingerprint = physicalFingerprint(for: device) else { continue }
            udidsByFingerprint[fingerprint, default: []].insert(device.id)
        }
        let udidByFingerprint = udidsByFingerprint.compactMapValues { deviceIds in
            deviceIds.count == 1 ? deviceIds.first : nil
        }
        let soleUDID = udidDevices.count == 1 ? udidDevices[0] : nil

        var mergedByCanonicalId: [String: Device] = [:]
        var firstSeenOrder: [String: Int] = [:]

        for (index, device) in devices.enumerated() {
            let canonicalId: String = {
                if ArgumentSanitizer.isValidDeviceUDID(device.id) {
                    return device.id
                }
                if let fingerprint = physicalFingerprint(for: device),
                   let matchedUDID = udidByFingerprint[fingerprint] {
                    return matchedUDID
                }
                if let soleUDID, resembles(device, soleUDID) {
                    return soleUDID.id
                }
                return device.id
            }()

            if firstSeenOrder[canonicalId] == nil {
                firstSeenOrder[canonicalId] = index
            }

            let remapped = remapDevice(device, to: canonicalId)
            if let existing = mergedByCanonicalId[canonicalId] {
                mergedByCanonicalId[canonicalId] = mergeDevice(existing, with: remapped)
            } else {
                mergedByCanonicalId[canonicalId] = remapped
            }
        }

        return mergedByCanonicalId
            .sorted { (lhs, rhs) in
                let leftOrder = firstSeenOrder[lhs.key] ?? Int.max
                let rightOrder = firstSeenOrder[rhs.key] ?? Int.max
                return leftOrder < rightOrder
            }
            .map(\.value)
    }

    private func physicalFingerprint(for device: Device) -> String? {
        let identityName = (device.deviceName ?? device.displayName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let productType = (device.productType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let productVersion = (device.productVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard !identityName.isEmpty || !productType.isEmpty || !productVersion.isEmpty else {
            return nil
        }
        return "\(identityName)|\(productType)|\(productVersion)"
    }

    private func resembles(_ lhs: Device, _ rhs: Device) -> Bool {
        if let lhsName = lhs.deviceName, let rhsName = rhs.deviceName,
           !lhsName.isEmpty, !rhsName.isEmpty, lhsName == rhsName {
            return true
        }
        return lhs.displayName == rhs.displayName
            || (lhs.productType == rhs.productType && lhs.productVersion == rhs.productVersion)
    }

    private func remapDevice(_ device: Device, to id: String) -> Device {
        Device(
            id: id,
            displayName: device.displayName,
            connectionType: device.connectionType,
            productType: device.productType,
            productVersion: device.productVersion,
            deviceName: device.deviceName
        )
    }

    private func mergeDevice(_ preferred: Device, with candidate: Device) -> Device {
        let isPreferredGeneric = preferred.displayName == "Paired iOS Device"
            || preferred.displayName == "iOS Device"
        let displayName = isPreferredGeneric ? candidate.displayName : preferred.displayName

        let deviceName = preferred.deviceName ?? candidate.deviceName
        let productType = preferred.productType ?? candidate.productType
        let productVersion = preferred.productVersion ?? candidate.productVersion
        let connectionType: ConnectionType = preferred.connectionType == .usb || candidate.connectionType == .usb
            ? .usb
            : preferred.connectionType

        return Device(
            id: preferred.id,
            displayName: displayName,
            connectionType: connectionType,
            productType: productType,
            productVersion: productVersion,
            deviceName: deviceName
        )
    }

    #if DEBUG
    func deduplicatedDevicesForTesting(_ devices: [Device]) -> [Device] {
        deduplicatePhysicalDevices(devices)
    }

    func recordKnownPairingRecordDevicesForTesting(_ devices: [Device]) {
        recordKnownPairingRecordDevices(devices)
    }
    #endif

    /// Discover devices known to pymobiledevice3 even before Bonjour/usbmux advertises
    /// them. Only filenames are read; pairing secrets never leave the record.
    /// The UDIDs from the pairing-record file names, as of the last refresh (G5 U2). Only Stop
    /// and Retry Disconnect read it; it never adds a device row.
    private(set) var knownPairingRecordDeviceIDs: [String] = []

    private func recordKnownPairingRecordDevices(_ devices: [Device]) {
        knownPairingRecordDeviceIDs = devices.map(\.id)
    }

    private func discoverKnownRemotePairingDevices() -> [Device] {
        let recordsDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pymobiledevice3", isDirectory: true)

        guard let filenames = try? FileManager.default.contentsOfDirectory(atPath: recordsDirectory.path) else {
            return []
        }

        return filenames.compactMap { filename in
            guard let deviceId = DevicePreparationPlanner.remotePairingDeviceId(from: filename) else {
                return nil
            }
            return Device(
                id: deviceId,
                displayName: "Paired iOS Device",
                connectionType: .wifi,
                productType: nil,
                productVersion: nil,
                deviceName: nil
            )
        }
    }

    /// Discover paired Network devices over Apple's `_apple-mobdev2._tcp` Bonjour service.
    ///
    /// This is independent of usbmux and is the supported pymobiledevice3 bridge for devices
    /// visible to CoreDevice/FlowDeck while usbmux has not created a Network entry.
    /// It runs in USB mode too (owner decision 2026-11-06): the Preferred Connection is
    /// not an exclusive transport restriction, and Wi-Fi visibility must stay known.
    private func discoverMobdev2Devices() async -> [Device] {
        await observeMobdev2()
    }

    /// One Bonjour observation: browse once and apply the result once. A caller that
    /// arrives while a browse is in flight joins it instead of spawning a second one.
    private func observeMobdev2() async -> [Device] {
        if let inFlight = mobdev2BrowseInFlight {
            return await inFlight.value
        }
        let browse = Task { [weak self] () -> [Device] in
            guard let self else { return [] }
            let output = await self.browseMobdev2()
            self.mobdev2BrowseInFlight = nil
            return self.applyMobdev2Observation(output)
        }
        mobdev2BrowseInFlight = browse
        return await browse.value
    }

    /// One `bonjour mobdev2` browse; nil when the command failed.
    private func browseMobdev2() async -> String? {
        let recordsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pymobiledevice3", isDirectory: true)
            .path
        let arguments = DevicePreparationPlanner.mobdev2BrowseArguments(
            pairingRecordsPath: recordsPath
        )

        do {
            return try await runPython(arguments: arguments, timeout: 10)
        } catch {
            Logger.debug(
                "mobdev2 discovery failed: \(error.localizedDescription)",
                category: .device
            )
            return nil
        }
    }

    /// Parses one mobdev2 browse result and records what it advertised, with per-device
    /// hysteresis: every UDID the run saw is kept and its miss count reset; every retained
    /// UDID it did not see (the run was empty, failed, or saw only other devices) counts a
    /// miss, and only `transportMissThreshold` misses in a row drop it. A UDID marked by
    /// `letTheNextBrowseDecide` is dropped by its first miss instead, and this run consumes
    /// every mark. Returns this run's devices, not the retained set.
    private func applyMobdev2Observation(_ output: String?) -> [Device] {
        let devices = output.map { parseDeviceListJSON($0, connectionType: .wifi) } ?? []
        let seen = Set(devices.map(\.id))
        var retained = networkAdvertisedDeviceIds
        for id in retained.subtracting(seen) {
            let misses = (networkAdvertisedMisses[id] ?? 0) + 1
            if misses >= transportMissThreshold || networkAdvertisedAwaitingFreshObservation.contains(id) {
                retained.remove(id)
                networkAdvertisedMisses[id] = nil
            } else {
                networkAdvertisedMisses[id] = misses
            }
        }
        networkAdvertisedAwaitingFreshObservation = []
        for id in seen {
            networkAdvertisedMisses[id] = nil
        }
        retained.formUnion(seen)
        if retained != networkAdvertisedDeviceIds {
            networkAdvertisedDeviceIds = retained
        }
        return devices
    }

    #if DEBUG
    func applyMobdev2ObservationForTesting(_ output: String?) -> [Device] {
        applyMobdev2Observation(output)
    }
    #endif

    /// Let the next Bonjour observation alone decide whether `deviceID` stays advertised:
    /// unseen, it is dropped at once instead of counting one hysteresis miss. Used when the
    /// transport browse resumes for the selected device after skipped refreshes, during
    /// which its entry aged only on the 120 s discovery browse (review 2026-11-01 v3).
    func letTheNextBrowseDecide(_ deviceID: String) {
        networkAdvertisedAwaitingFreshObservation.insert(deviceID)
    }

    // MARK: Helper connect hint

    /// The phones automatic reconnect counts as visible again. In USB mode a phone seen
    /// only by mobdev2 Bonjour is left out (owner decision 2026-11-06, until the Part C
    /// recovery design): the helper connects over USB there (`helperConnectTransport`), so
    /// counting it would start USB attempts that cannot succeed.
    nonisolated static func reconnectVisibleDeviceIDs(
        usb: Set<String>,
        network: Set<String>,
        bonjour: Set<String>,
        mode: ConnectionMode
    ) -> Set<String> {
        let direct = usb.union(network)
        switch mode {
        case .usb: return direct
        case .wifi: return direct.union(bonjour)
        }
    }

    /// The transport hint for opening the location helper's connection to `deviceID`. It
    /// decides whether the helper may try its mobdev2 (Bonjour, Wi-Fi) lane, so it follows
    /// the connection mode, as Start does: USB Only asks for USB and never crosses to
    /// Wi-Fi; Wi-Fi Only asks for Network. The row's type is not used: it stays `.usb`
    /// until discovery relabels it (up to 120 s after the cable is pulled), review
    /// 2026-11-01 v3.
    func helperConnectTransport(for deviceID: String) -> LocationTransport {
        switch connectionMode {
        case .usb: return .usb
        case .wifi: return .wifi
        }
    }

    // MARK: USB Device Discovery (pymobiledevice3 usbmux list)
    private func discoverUSBDevices() async -> DiscoveryAttempt {
        do {
            let output = try await runPython(arguments: [
                "-m", "pymobiledevice3",
                "usbmux", "list"
            ])

            // PR 11 review round 4: an unreadable scan is not an absence, so it is no transport miss.
            if let failure = Self.usbDiscoveryReadFailure(output) {
                Logger.error(failure, category: .device)
                return DiscoveryAttempt(devices: [], errorMessage: failure)
            }
            applyUsbmuxTransportObservation(output)
            let baseDevices = parseDeviceListJSON(output, connectionType: ConnectionType.usb)

            // For each USB device, fetch detailed lockdown info to get DeviceName
            // Use structured concurrency so cancellation propagates to all child probes (BL-022 / AUDIT-19).
            let enrichedByIndex = await withTaskGroup(of: (Int, Device).self) { group in
                for (index, baseDevice) in baseDevices.enumerated() {
                    group.addTask {
                        if let cachedDevice = await self.deviceCache.getCachedDevice(udid: baseDevice.id) {
                            return (index, Device(
                                id: cachedDevice.id,
                                displayName: cachedDevice.displayName,
                                connectionType: baseDevice.connectionType,
                                productType: cachedDevice.productType,
                                productVersion: cachedDevice.productVersion,
                                deviceName: cachedDevice.deviceName
                            ))
                        }
                        if let enrichedDevice = await self.fetchUSBDeviceInfo(udid: baseDevice.id, baseDevice: baseDevice) {
                            await self.deviceCache.cacheDevice(enrichedDevice, source: .usb)
                            return (index, enrichedDevice)
                        }
                        return (index, baseDevice)
                    }
                }
                var results: [(Int, Device)] = []
                results.reserveCapacity(baseDevices.count)
                for await pair in group {
                    results.append(pair)
                }
                return results
            }
            if Task.isCancelled {
                return DiscoveryAttempt(devices: [], errorMessage: "usbmux discovery cancelled")
            }
            let devices = enrichedByIndex.sorted(by: { $0.0 < $1.0 }).map(\.1)

            return DiscoveryAttempt(devices: devices, errorMessage: nil)
        } catch {
            Logger.error(
                "Authoritative usbmux discovery failed: \(error.localizedDescription)",
                category: .device
            )
            return DiscoveryAttempt(
                devices: [],
                errorMessage: "usbmux discovery failed: \(error.localizedDescription)"
            )
        }
    }

    // MARK: Fetch USB Device Info via Lockdown
    private func fetchUSBDeviceInfo(udid: String, baseDevice: Device) async -> Device? {
        do {
            let output = try await runPython(arguments: [
                "-m", "pymobiledevice3",
                "lockdown", "info",
                "--udid", udid
            ], timeout: 10.0)

            let device = Device.enrichedFromLockdownInfo(udid: udid, output: output, base: baseDevice)
            Logger.debug("Enriched USB device info: \(device.displayName) [\(udid)]", category: .device)
            return device
        } catch {
            Logger.debug("Failed to fetch USB device lockdown info for \(udid): \(error)", category: .device)
            return nil
        }
    }

    /// F-14: every JSON array of objects in noisy subprocess stdout, read by the shared
    /// `JSONObjectArrayScanner` (string-aware bracket matching under one work budget, so
    /// a `]` before the `[`, bracketed log prefixes or a bracket flood never trap or
    /// stall). Every array counts, as in the USB check, so an empty array printed before
    /// the list hides no phone (PR 11 review). Output the scan could not read to the end
    /// is nil like malformed output, never the lists before the cutoff: a partial list
    /// could drop a phone listed later (PR 11 review round 3).
    static func parseJSONObjectArray(from output: String) -> [[String: Any]]? {
        let scan = JSONObjectArrayScanner.scan(output)
        guard scan.isComplete, !scan.arrays.isEmpty else { return nil }
        return Array(scan.arrays.joined())
    }

    /// Discovery reads usbmux output as Start's USB check does (PR 11 review round 3):
    /// output the scan could not read to the end is a failed read, which keeps the phones
    /// discovery knows, not a list without the phones after the cutoff.
    static func usbDiscoveryReadFailure(_ output: String) -> String? {
        JSONObjectArrayScanner.scan(output).isComplete
            ? nil : "usbmux discovery failed: the device list output could not be read to the end"
    }

    private func parseDeviceListJSON(_ output: String, connectionType: ConnectionType) -> [Device] {
        var devices: [Device] = []

        // stdout may carry log noise around the JSON array; stderr never reaches
        // this string (F-08) and malformed input degrades to an empty list (F-14).
        guard let jsonArray = Self.parseJSONObjectArray(from: output) else {
            Logger.debug("No JSON device array found in device list output", category: .device)
            return []
        }

        for item in jsonArray {
            guard let udid = item["UniqueDeviceID"] as? String ?? item["Identifier"] as? String else {
                continue
            }

            let deviceName = item["DeviceName"] as? String ?? "iOS Device"
            let productType = item["ProductType"] as? String
            let productVersion = item["ProductVersion"] as? String
            let deviceClass = item["DeviceClass"] as? String

            // Determine connection type from JSON if available
            var connType = connectionType
            if let jsonConnType = item["ConnectionType"] as? String {
                // "Network" means connected via lockdown tunnel
                connType = jsonConnType.lowercased().contains("usb") ? .usb : .wifi
            }

            let displayName = Device.composedDisplayName(
                deviceName: deviceName, productType: productType, deviceClass: deviceClass, productVersion: productVersion
            )

            let device = Device(
                id: udid,
                displayName: displayName,
                connectionType: connType,
                productType: productType,
                productVersion: productVersion,
                deviceName: deviceName
            )

            if let existingIndex = devices.firstIndex(where: { $0.id == udid }) {
                if connType == .usb && devices[existingIndex].connectionType != .usb {
                    devices[existingIndex] = device
                }
            } else {
                devices.append(device)
                Logger.debug("Found device: \(displayName) [\(udid)] via \(connType)", category: .device)
            }
        }

        return devices
    }

    // MARK: Connection Management
    func disconnect() async {
        await sessionController.endSession()
        connectionState = .disconnected
    }

    // MARK: Python Command Execution
    /// Run a python3 probe through the bounded subprocess boundary (F-08): separate
    /// stdout/stderr pipes drained concurrently under one deadline, SIGTERM→SIGKILL
    /// escalation, a 1 MB streaming cap, and an explicit exit status.
    ///
    /// Returns **stdout only** — stderr is diagnostics and never contaminates the
    /// JSON/text the discovery parsers consume (F-14). A non-zero exit, timeout,
    /// output overflow, cancellation, or launch failure throws `DeviceError` whose
    /// message carries the subprocess's own stderr tail: callers such as
    /// `DeveloperDiskImagePreparer` match pymobiledevice3 markers
    /// (`DeviceNotFoundError`, `Device is not connected`) in the thrown error.
    func runPython(arguments: [String], timeout: TimeInterval = 30.0) async throws -> String {
        let result = await subprocessRunner(python3Path, arguments, timeout)
        return try Self.subprocessProbeOutput(
            result,
            command: "python3 \(arguments.first ?? "")",
            timeout: timeout
        )
    }

    /// Interpret one separated-stream result for the python/command probes: stdout
    /// on a clean exit; a `DeviceError.commandFailed` carrying bounded stderr/stdout
    /// tails otherwise, so subprocess error markers survive into caller matching.
    private static func subprocessProbeOutput(
        _ result: BoundedSeparatedProcessResult,
        command: String,
        timeout: TimeInterval
    ) throws -> String {
        switch result.termination {
        case .exited(0):
            return result.stdout
        case .exited(let status):
            throw DeviceError.commandFailed(
                "\(command) exited with status \(status)\(subprocessFailureDetail(result))"
            )
        case .timedOut:
            throw DeviceError.commandFailed("\(command) timed out after \(timeout) seconds")
        case .outputLimitExceeded:
            throw DeviceError.commandFailed("\(command) exceeded the 1 MB output limit")
        case .cancelled:
            throw DeviceError.commandFailed("\(command) was cancelled")
        case .launchFailed(let reason):
            throw DeviceError.commandFailed("\(command) could not start: \(reason)")
        }
    }

    /// Bounded tail of both streams for failure messages — stderr first (errors
    /// live there), stdout as fallback/context. Never more than ~16 lines.
    private static func subprocessFailureDetail(_ result: BoundedSeparatedProcessResult) -> String {
        var parts: [String] = []
        let stderrTail = result.stderr.split(separator: "\n").suffix(8).joined(separator: "\n")
        let stdoutTail = result.stdout.split(separator: "\n").suffix(8).joined(separator: "\n")
        if !stderrTail.isEmpty { parts.append(stderrTail) }
        if !stdoutTail.isEmpty { parts.append(stdoutTail) }
        return parts.isEmpty ? "" : ": \(parts.joined(separator: " | "))"
    }

    // MARK: Legacy Command Execution (for pgrep etc)
    /// Same bounded boundary as `runPython` for arbitrary executables (F-08).
    private func runCommand(_ command: String, arguments: [String] = [], timeout: TimeInterval = 10.0) async throws -> String {
        let result = await subprocessRunner(command, arguments, timeout)
        return try Self.subprocessProbeOutput(result, command: command, timeout: timeout)
    }

    // MARK: Convenience Methods
    var hasDevices: Bool {
        !devices.isEmpty
    }

    var isConnected: Bool {
        connectionState.isConnected
    }

    /// Sets the connection mode and the tunnel mode it names, so the two stored settings
    /// always agree. A changed tunnel mode restarts a running tunnel.
    func setConnectionMode(_ mode: ConnectionMode) {
        connectionMode = mode
        settings.set(mode.rawValue, forKey: ConnectionSettingsMigration.connectionModeKey)
        updateDiscoveryAdvertBrowsing()
        let tunnelMode = mode.tunnelMode
        Task { @MainActor in
            let manager = TunneldManager.shared
            let previous = manager.preferredMode
            manager.preferredMode = tunnelMode
            if Self.switchRestartsTunnel(from: previous, to: tunnelMode,
                                         tunnelRunning: manager.isRunning || manager.isStarting) {
                await manager.restartTunnel()
            }
            await refreshDevices()
        }
    }

    /// A new tunnel mode restarts a running (or starting) tunnel; the same mode does not.
    /// The restart ends a held location (AppState treats it as a Stop).
    nonisolated static func switchRestartsTunnel(from previous: TunnelMode, to next: TunnelMode, tunnelRunning: Bool) -> Bool {
        previous != next && tunnelRunning
    }

    /// Refresh every live transport source on the same cadence: usbmux (USB and Network
    /// sets) first, then, in either connection mode, the mobdev2 Bonjour set when
    /// `browseBonjour` says this refresh's usbmux result leaves it something to decide.
    /// usbmux is applied before the ~5 s browse starts, so the browse never delays it, and
    /// the browse decision reads fresh usbmux sets rather than the previous refresh's.
    /// A skipped browse is neither a hit nor a miss.
    func refreshTransportAvailability(
        browseBonjour shouldBrowse: (_ usbmuxUSB: Set<String>, _ usbmuxNetwork: Set<String>) -> Bool = { _, _ in true }
    ) async {
        defer { reconcileFastDiscovery() }
        await refreshUsbmuxTransport()
        guard shouldBrowse(usbDirectDeviceIds, wifiDirectDeviceIds) else { return }
        _ = await observeMobdev2()
    }

    private func refreshUsbmuxTransport() async {
        do {
            let output = try await runPython(arguments: [
                "-m", "pymobiledevice3", "usbmux", "list",
            ])
            // An unreadable scan keeps the transports as they are (PR 11 review round 4).
            guard Self.usbDiscoveryReadFailure(output) == nil else { return }
            applyUsbmuxTransportObservation(output)
        } catch {
            applyUsbmuxTransportObservation("[]")
        }
    }

    /// Update USB/Wi-Fi availability from usbmux JSON. Requires several misses before dropping a link.
    private func applyUsbmuxTransportObservation(_ output: String) {
        var sawUSB = false
        var sawWiFi = false
        var observedUSBDeviceIds = Set<String>()
        var observedWiFiDeviceIds = Set<String>()

        // Same guarded extraction as device-list parsing (F-14): bracket ordering
        // bugs and log prefixes degrade to "no transport seen" — a hysteresis miss —
        // never a fatal range trap.
        if let items = Self.parseJSONObjectArray(from: output) {
            for item in items {
                let type = (item["ConnectionType"] as? String ?? "").lowercased()
                let deviceId = item["UniqueDeviceID"] as? String
                    ?? item["Identifier"] as? String
                if type.contains("usb") {
                    sawUSB = true
                    if let deviceId { observedUSBDeviceIds.insert(deviceId) }
                } else if type.contains("network") || type.contains("wifi") {
                    sawWiFi = true
                    if let deviceId { observedWiFiDeviceIds.insert(deviceId) }
                }
            }
        }

        if sawUSB {
            usbTransportMisses = 0
            usbTransportAvailable = true
            usbDirectDeviceIds = observedUSBDeviceIds
        } else {
            usbTransportMisses += 1
            if usbTransportMisses >= transportMissThreshold {
                usbTransportAvailable = false
                usbDirectDeviceIds = []
            }
        }

        if sawWiFi {
            wifiTransportMisses = 0
            wifiTransportAvailable = true
            wifiDirectDeviceIds = observedWiFiDeviceIds
        } else {
            wifiTransportMisses += 1
            if wifiTransportMisses >= transportMissThreshold {
                wifiTransportAvailable = false
                wifiDirectDeviceIds = []
            }
        }
    }
}

extension DeviceManager {
    var isDiscoveryAdvertWakeInFlight: Bool { discoveryAdvertCoordinator.isWakeInFlight }

    var hasLiveReachableDevice: Bool {
        let heldID = heldConnectionDeviceIdProvider()
        return devices.contains { device in
            usbDirectDeviceIds.contains(device.id) || wifiDirectDeviceIds.contains(device.id)
                || networkAdvertisedDeviceIds.contains(device.id) || (heldID != nil && device.id == heldID)
        }
    }

    fileprivate func scheduleAutoRefreshLoop() {
        refreshTask?.cancel()
        autoRefreshGeneration &+= 1
        let loopGen = autoRefreshGeneration
        scheduledAutoRefreshInterval = nil
        let sleeper = autoRefreshSleeper
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                let nextInterval: TimeInterval? = {
                    guard let self, self.autoRefreshEnabled, self.autoRefreshGeneration == loopGen else { return nil }
                    let interval = DeviceDiscoveryRefreshPolicy.interval(hasLiveReachableDevice: self.hasLiveReachableDevice)
                    self.scheduledAutoRefreshInterval = interval
                    return interval
                }()
                guard let interval = nextInterval else { return }
                do {
                    try await sleeper.sleep(seconds: interval)
                } catch {
                    if self?.autoRefreshGeneration == loopGen { self?.scheduledAutoRefreshInterval = nil }
                    return
                }
                if self?.autoRefreshGeneration == loopGen { self?.scheduledAutoRefreshInterval = nil }
                guard !Task.isCancelled else { return }
                await self?.runScheduledAutoRefreshTick()
            }
        }
    }

    fileprivate func runScheduledAutoRefreshTick() async {
        guard autoRefreshEnabled, !isScanning else { return }
        await refreshDevices()
    }

    fileprivate func reconcileFastDiscovery() {
        if autoRefreshEnabled, refreshTask != nil, !hasLiveReachableDevice,
           scheduledAutoRefreshInterval == DeviceDiscoveryRefreshPolicy.steadyInterval {
            scheduleAutoRefreshLoop()
        }
        updateDiscoveryAdvertBrowsing()
    }

    fileprivate func updateDiscoveryAdvertBrowsing() {
        let armed = autoRefreshEnabled && refreshTask != nil && connectionMode == .wifi && !hasLiveReachableDevice
        discoveryAdvertCoordinator.update(
            armed: armed,
            canWake: { [weak self] in self?.autoRefreshEnabled == true && self?.isScanning == false },
            onWake: { [weak self] in
                guard let self, !Task.isCancelled, self.autoRefreshEnabled, !self.isScanning else { return }
                await self.refreshDevices()
            }
        )
    }
}
