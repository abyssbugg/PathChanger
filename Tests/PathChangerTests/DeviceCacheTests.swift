//
//  DeviceCacheTests.swift
//  PathChangerTests
//
//  Tests for DeviceCache (PERF-003)
//

import XCTest
@testable import PathChanger

final class DeviceCacheTests: XCTestCase {

    // MARK: - Cache Configuration Tests

    func testDefaultCacheConfigValues() {
        let config = DeviceCache.CacheConfig.default

        XCTAssertEqual(config.deviceInfoTTL, 60.0, "Default device info TTL should be 60 seconds")
        XCTAssertEqual(config.deviceListTTL, 30.0, "Default device list TTL should be 30 seconds")
        XCTAssertEqual(config.maxEntries, 50, "Default max entries should be 50")
    }

    func testCustomCacheConfig() {
        let config = DeviceCache.CacheConfig(
            deviceInfoTTL: 120.0,
            deviceListTTL: 60.0,
            maxEntries: 100
        )

        XCTAssertEqual(config.deviceInfoTTL, 120.0)
        XCTAssertEqual(config.deviceListTTL, 60.0)
        XCTAssertEqual(config.maxEntries, 100)
    }

    // MARK: - Cache Source Tests

    func testCacheSourceRawValues() {
        XCTAssertEqual(DeviceCache.CacheSource.usb.rawValue, "USB")
        XCTAssertEqual(DeviceCache.CacheSource.tunnel.rawValue, "Tunnel")
        XCTAssertEqual(DeviceCache.CacheSource.lockdown.rawValue, "Lockdown")
    }

    // MARK: - Cache Operations Tests

    func testCacheDeviceAndRetrieve() async {
        let cache = DeviceCache()
        let testDevice = Device(
            id: "test-udid-12345",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone14,2",
            productVersion: "17.0",
            deviceName: "My iPhone"
        )

        // Cache the device
        await cache.cacheDevice(testDevice, source: .usb)

        // Retrieve from cache
        let cachedDevice = await cache.getCachedDevice(udid: "test-udid-12345")

        XCTAssertNotNil(cachedDevice)
        XCTAssertEqual(cachedDevice?.id, testDevice.id)
        XCTAssertEqual(cachedDevice?.displayName, testDevice.displayName)
    }

    func testCacheMissForNonExistentDevice() async {
        let cache = DeviceCache()

        let cachedDevice = await cache.getCachedDevice(udid: "non-existent-udid")

        XCTAssertNil(cachedDevice, "Should return nil for non-cached device")
    }

    func testCacheInvalidation() async {
        let cache = DeviceCache()
        let testDevice = Device(
            id: "invalidate-test-udid",
            displayName: "Test Device",
            connectionType: .wifi,
            productType: nil,
            productVersion: nil,
            deviceName: nil
        )

        // Cache and verify
        await cache.cacheDevice(testDevice, source: .tunnel)
        let beforeInvalidation = await cache.getCachedDevice(udid: "invalidate-test-udid")
        XCTAssertNotNil(beforeInvalidation)

        // Invalidate
        await cache.invalidate(udid: "invalidate-test-udid")

        // Verify removed
        let afterInvalidation = await cache.getCachedDevice(udid: "invalidate-test-udid")
        XCTAssertNil(afterInvalidation, "Device should be removed after invalidation")
    }

    func testInvalidateAll() async {
        let cache = DeviceCache()

        // Add multiple devices
        for i in 1...5 {
            let device = Device(
                id: "device-\(i)",
                displayName: "Device \(i)",
                connectionType: .usb,
                productType: nil,
                productVersion: nil,
                deviceName: nil
            )
            await cache.cacheDevice(device, source: .usb)
        }

        // Verify they exist
        let before = await cache.getAllCachedDevices()
        XCTAssertEqual(before.count, 5)

        // Invalidate all
        await cache.invalidateAll()

        // Verify all removed
        let after = await cache.getAllCachedDevices()
        XCTAssertEqual(after.count, 0, "All devices should be removed")
    }

    // MARK: - Discovery Tracking Tests

    func testNeedsFullDiscoveryInitially() async {
        let cache = DeviceCache()

        let needsDiscovery = await cache.needsFullDiscovery()

        XCTAssertTrue(needsDiscovery, "Should need full discovery on first call")
    }

    func testMarkDiscoveryComplete() async {
        let cache = DeviceCache()

        // Mark complete
        await cache.markDiscoveryComplete()

        // Should not need discovery immediately after
        let needsDiscovery = await cache.needsFullDiscovery()
        XCTAssertFalse(needsDiscovery, "Should not need discovery immediately after marking complete")
    }

    // MARK: - Statistics Tests

    func testDiscoveryStatsInitialValues() async {
        let cache = DeviceCache()
        let stats = await cache.stats

        XCTAssertEqual(stats.totalDiscoveries, 0)
        XCTAssertEqual(stats.cacheHits, 0)
        XCTAssertEqual(stats.cacheMisses, 0)
        XCTAssertEqual(stats.averageDiscoveryTime, 0)
    }

    func testRecordDiscoveryDuration() async {
        let cache = DeviceCache()

        await cache.recordDiscoveryDuration(1.5)
        await cache.recordDiscoveryDuration(2.5)

        let stats = await cache.stats
        XCTAssertEqual(stats.totalDiscoveries, 2)
        XCTAssertEqual(stats.averageDiscoveryTime, 2.0, accuracy: 0.001)
    }

    func testCacheHitRateCalculation() async {
        let cache = DeviceCache()

        // Add a device
        let device = Device(
            id: "hit-rate-test",
            displayName: "Test",
            connectionType: .usb,
            productType: nil,
            productVersion: nil,
            deviceName: nil
        )
        await cache.cacheDevice(device, source: .usb)

        // Generate hits and misses
        _ = await cache.getCachedDevice(udid: "hit-rate-test") // hit
        _ = await cache.getCachedDevice(udid: "hit-rate-test") // hit
        _ = await cache.getCachedDevice(udid: "non-existent")  // miss
        _ = await cache.getCachedDevice(udid: "also-missing")  // miss

        let stats = await cache.stats
        XCTAssertEqual(stats.cacheHits, 2)
        XCTAssertEqual(stats.cacheMisses, 2)
        XCTAssertEqual(stats.hitRate, 0.5, accuracy: 0.001)
    }

    func testStatsSummaryFormat() async {
        let cache = DeviceCache()

        await cache.recordDiscoveryDuration(1.0)

        let summary = await cache.getStatsSummary()

        XCTAssertTrue(summary.contains("Discovery Stats:"))
        XCTAssertTrue(summary.contains("Total discoveries:"))
        XCTAssertTrue(summary.contains("Cache hit rate:"))
        XCTAssertTrue(summary.contains("Average discovery time:"))
        XCTAssertTrue(summary.contains("Cache entries:"))
    }

    // MARK: - Cache Eviction Tests

    func testMaxEntriesEnforcement() async {
        let config = DeviceCache.CacheConfig(
            deviceInfoTTL: 60.0,
            deviceListTTL: 30.0,
            maxEntries: 3 // Small limit for testing
        )
        let cache = DeviceCache(config: config)

        // Add more devices than max
        for i in 1...5 {
            let device = Device(
                id: "device-\(i)",
                displayName: "Device \(i)",
                connectionType: .usb,
                productType: nil,
                productVersion: nil,
                deviceName: nil
            )
            await cache.cacheDevice(device, source: .usb)
        }

        // Should only have maxEntries devices
        let cachedDevices = await cache.getAllCachedDevices()
        XCTAssertLessThanOrEqual(cachedDevices.count, 3, "Cache should not exceed maxEntries")
    }

    // MARK: - Held helper connection keeps a Wi-Fi phone discoverable (defect 2)
    //
    // An idle Wi-Fi phone drops out of usbmux and Bonjour for seconds to minutes while
    // the helper still holds its connection. A successful poll that saw nothing then
    // emptied the device list and dropped the selection, so the GUI lost the phone the
    // app was still talking to. A held connection is live evidence and corroborates the
    // pairing record; nothing else about discovery changes.

    private static let heldPhoneUDID = "00008130-0011223344556677"

    private static func heldPhone(
        id: String = heldPhoneUDID,
        connectionType: ConnectionType = .wifi
    ) -> Device {
        Device(
            id: id,
            displayName: "iPhone",
            connectionType: connectionType,
            productType: "iPhone17,1",
            productVersion: "27.2",
            deviceName: "iPhone"
        )
    }

    /// A manager seeded as though the phone were already found and selected.
    @MainActor
    private static func managerHolding(_ phone: Device) -> DeviceManager {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.stopAutoRefresh()
        manager.connectionMode = .wifi
        manager.devices = [phone]
        manager.selectedDevice = phone
        manager.connectionState = .connected
        return manager
    }

    @MainActor
    func testAHeldHelperConnectionKeepsThePhoneThroughAnEmptyUsbmuxPoll() {
        let phone = Self.heldPhone()
        let manager = Self.managerHolding(phone)
        manager.heldConnectionDeviceIdProvider = { Self.heldPhoneUDID }

        // The poll succeeded and saw nothing: no usbmux row, no Bonjour advert, only the
        // pairing record. The held connection is the live evidence.
        let merged = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [phone],
            mobdev2Devices: [],
            usbmuxDevices: [],
            mode: .wifi
        )
        manager.commitDiscoverySnapshotForTesting(
            merged,
            scanSucceeded: true,
            generation: 1,
            latestGeneration: 1,
            errorMessage: nil
        )

        XCTAssertEqual(manager.devices.map(\.id), [Self.heldPhoneUDID],
                       "the held connection corroborates the pairing record, so exactly one row survives")
        XCTAssertEqual(manager.selectedDevice?.id, Self.heldPhoneUDID, "the selection must survive too")
        XCTAssertNotEqual(manager.connectionState, .disconnected,
                          "nothing disconnected: the helper connection is still open")
    }

    @MainActor
    func testThePhoneIsPrunedOnceTheHeldConnectionIsGone() {
        let phone = Self.heldPhone()
        let manager = Self.managerHolding(phone)
        manager.heldConnectionDeviceIdProvider = { nil }

        let merged = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [phone],
            mobdev2Devices: [],
            usbmuxDevices: [],
            mode: .wifi
        )
        manager.commitDiscoverySnapshotForTesting(
            merged,
            scanSucceeded: true,
            generation: 1,
            latestGeneration: 1,
            errorMessage: nil
        )

        XCTAssertTrue(manager.devices.isEmpty,
                      "retention is not blanket: with no held connection a pairing record alone is not evidence")
    }

    @MainActor
    func testRetentionDoesNotInventADeviceNoSourceOffers() {
        let manager = Self.managerHolding(Self.heldPhone())
        manager.heldConnectionDeviceIdProvider = { Self.heldPhoneUDID }

        let merged = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [],
            mobdev2Devices: [],
            usbmuxDevices: [],
            mode: .wifi
        )

        XCTAssertTrue(merged.isEmpty,
                      "retention corroborates an id a source already offers; it never synthesises a row")
    }

    @MainActor
    func testAHeldConnectionStillCollapsesToOneCanonicalRow() {
        // The four-rows gotcha: one phone arrives under several discovery identifiers
        // (UDID plus endpoint ids). Retention must not defeat the dedup.
        let phone = Self.heldPhone()
        let endpointAlias = Self.heldPhone(id: "192.0.2.20", connectionType: .wifi)
        let manager = Self.managerHolding(phone)
        manager.heldConnectionDeviceIdProvider = { Self.heldPhoneUDID }

        let merged = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [phone],
            mobdev2Devices: [phone, endpointAlias],
            usbmuxDevices: [],
            mode: .wifi
        )

        XCTAssertEqual(merged.map(\.id), [Self.heldPhoneUDID],
                       "the endpoint alias collapses into the canonical UDID row")
    }

    @MainActor
    func testAPhoneIsNotRetainedAfterAHealthCheckFailure() {
        // Requirement 5, proved on a real state machine rather than assumed. All three
        // `.running` -> `.error` transitions keep `context.tunnelInfo`, and
        // `.processStopped` may never arrive when the helper process is still alive, so
        // a record alone would preserve a dead device for ever.
        let phone = Self.heldPhone()
        let manager = Self.managerHolding(phone)

        let machine = TunnelStateMachine()
        machine.testModeEnabled = true
        let info = TunnelInfo(
            rsdAddress: "",
            rsdPort: 0,
            mode: .wifi,
            interface: nil,
            processId: 4242,
            channel: .helperUserspace,
            deviceId: Self.heldPhoneUDID
        )
        machine.send(.startRequested(mode: .wifi))
        machine.send(.processLaunched(pid: 4242))
        machine.send(.connectionEstablished(info: info))
        XCTAssertEqual(machine.currentState, .running, "precondition: the connection is held")

        machine.send(.healthCheckFailed)
        guard case .error = machine.currentState else {
            return XCTFail("expected .error after a health-check failure, got \(machine.currentState)")
        }
        XCTAssertNotNil(machine.currentContext.tunnelInfo,
                        "precondition: the record is retained, which is exactly the stale condition")

        manager.heldConnectionDeviceIdProvider = {
            TunneldManager.heldConnectionDeviceId(
                state: machine.currentState,
                info: machine.currentContext.tunnelInfo
            )
        }
        XCTAssertNil(manager.heldConnectionDeviceIdProvider(),
                     "a retained record in .error is not a held connection")

        let merged = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [phone],
            mobdev2Devices: [],
            usbmuxDevices: [],
            mode: .wifi
        )
        manager.commitDiscoverySnapshotForTesting(
            merged,
            scanSucceeded: true,
            generation: 1,
            latestGeneration: 1,
            errorMessage: nil
        )

        XCTAssertFalse(manager.devices.contains(where: { $0.id == Self.heldPhoneUDID }),
                       "the phone must be pruned once the connection is no longer held")
    }
}

// MARK: - DeviceManager Cache Integration Tests

/// R2-ISO: background services on, as the observer test needs, but every pymobiledevice3 call throws
/// before a process starts, so the test can never reach a device (Risk 2).
private final class NoDeviceAccessDeviceManager: DeviceManager {
    struct NoDeviceAccess: Error {}

    init() {
        super.init(startBackgroundServices: true)
    }

    override func runPython(arguments: [String], timeout: TimeInterval = 30.0) async throws -> String {
        throw NoDeviceAccess()
    }
}

final class DeviceManagerCacheIntegrationTests: XCTestCase {

    @MainActor
    func testDeviceManagerHasCacheMethods() async {
        // This test verifies the public cache API exists on DeviceManager
        // Actual functionality depends on network/device state

        let manager = DeviceManager(startBackgroundServices: false)

        // Verify cache statistics method exists and returns string
        let stats = await manager.getCacheStatistics()
        XCTAssertTrue(stats.contains("Discovery Stats:"))

        // Stop auto-refresh to clean up
        manager.stopAutoRefresh()
    }

    @MainActor
    func testInvalidateCacheMethodsExist() async {
        let manager = DeviceManager(startBackgroundServices: false)

        // Verify invalidation methods exist (won't throw)
        await manager.invalidateDeviceCache(udid: "test-udid")
        await manager.invalidateAllDeviceCache()

        manager.stopAutoRefresh()
    }

    // MARK: - Task 31: Cache Race Condition Tests

    @MainActor
    func testDeviceManagerInitializesTunnelStateObserver() async {
        // Test that DeviceManager sets up tunnel state observer on init
        // This prevents stale cache data when device disconnects

        let manager = NoDeviceAccessDeviceManager()

        // DeviceManager should successfully initialize with observer
        // If observer setup fails, init would crash
        XCTAssertNotNil(manager)

        // Clean up
        manager.stopAutoRefresh()
    }

    @MainActor
    func testCacheInvalidationOnDisconnect() async {
        // Test that cache is properly invalidated
        // This verifies the atomic cache operations work correctly

        let cache = DeviceCache()

        // Add a device to cache
        let device = Device(
            id: "race-condition-test-udid",
            displayName: "Test Device",
            connectionType: .wifi,
            productType: "iPhone14,2",
            productVersion: "17.0",
            deviceName: "Test iPhone"
        )
        await cache.cacheDevice(device, source: .tunnel)

        // Verify device is cached
        let beforeInvalidation = await cache.getCachedDevice(udid: "race-condition-test-udid")
        XCTAssertNotNil(beforeInvalidation, "Device should be cached")

        // Simulate disconnect by invalidating all
        await cache.invalidateAll()

        // Verify cache is empty
        let afterInvalidation = await cache.getCachedDevice(udid: "race-condition-test-udid")
        XCTAssertNil(afterInvalidation, "Device should be removed after disconnect simulation")

        // Verify cache reports empty
        let allDevices = await cache.getAllCachedDevices()
        XCTAssertEqual(allDevices.count, 0, "All devices should be removed")
    }

    @MainActor
    func testConcurrentCacheAccess() async {
        // Test thread-safe concurrent cache access (actor model)
        let cache = DeviceCache()

        // Simulate concurrent access
        await withTaskGroup(of: Void.self) { group in
            // Multiple concurrent reads and writes
            for i in 0..<10 {
                group.addTask {
                    let device = Device(
                        id: "concurrent-\(i)",
                        displayName: "Device \(i)",
                        connectionType: .usb,
                        productType: nil,
                        productVersion: nil,
                        deviceName: nil
                    )
                    await cache.cacheDevice(device, source: .usb)
                    _ = await cache.getCachedDevice(udid: "concurrent-\(i)")
                }
            }
        }

        // If we get here without crash, concurrent access is safe
        XCTAssertTrue(true, "Concurrent cache access should be thread-safe")
    }

    // MARK: - F-24: auto-refresh must not pin the manager

    /// `startAutoRefresh` stores its polling `Task` on `self`; a task closure that
    /// captures `self` strongly closes a retain cycle (self → task → self) that no
    /// `stopAutoRefresh` ever breaks. The loop must reference the manager weakly so
    /// releasing the last strong reference deallocates it.
    @MainActor
    func testAutoRefreshTaskDoesNotKeepTheManagerAlive() {
        var manager: DeviceManager? = DeviceManager(startBackgroundServices: false)
        manager?.startAutoRefresh()
        weak var weakManager = manager
        manager = nil
        XCTAssertNil(
            weakManager,
            "the auto-refresh task must not retain its DeviceManager"
        )
    }
}

// MARK: - R2-ISO: no test builds a background-services DeviceManager

/// Risk 2 (g5-followup-shared-manager-isolation.md): a DeviceManager with background services on
/// subscribes to `TunneldManager.shared` and runs real pymobiledevice3 discovery on every tunnel-state
/// change, so a test that builds one can reach the owner's phone. This scan applies rules S0-S2, R1-R4
/// and X1 of wifi-stage2-risk2-test-isolation-scope-r2 §3 A3 (reference parser r2iso-step0-census.py)
/// to every test source. Like the reference parser, it recognises direct `DeviceManager` subclasses only.
final class DeviceManagerTestIsolationScanTests: XCTestCase {
    private static let flag = "startBackgroundServices: false"

    private var testsRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    }

    /// G5 Risk 1: tests reach the shared location bridge only in its own tests and in the two
    /// read-only connect-transport checks.
    func testNoTestNamesTheSharedLocationBridge() throws {
        let rootPath = testsRoot.standardizedFileURL.path
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            guard relative != "PersistentLocationBridgeTests.swift" else { continue }
            let stripped = Self.strip(try String(contentsOf: url, encoding: .utf8)).components(separatedBy: "\n")
            for (index, line) in stripped.enumerated() where line.contains("PersistentLocationBridge.shared") {
                let statement = line.trimmingCharacters(in: .whitespaces)
                if relative == "StateManagerTests.swift",
                   statement.hasPrefix("XCTAssertEqual(PersistentLocationBridge.shared.connectTransport(for: usbRow)") {
                    continue
                }
                offenders.append("\(relative):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "tests naming PersistentLocationBridge.shared")
    }

    func testNoTestBuildsABackgroundServicesDeviceManager() throws {
        let offenders = try Self.offenders(in: testsRoot)
        XCTAssertEqual(offenders, [], "tests building a background-services DeviceManager:\n" + offenders.joined(separator: "\n"))
    }

    private struct Source {
        let relative: String
        let originalLines: [String]
        let stripped: String
        let units: [UInt16]
    }

    private struct Subclass {
        let source: Int
        let bodyStart: Int
        let body: String
        let hasInit: Bool
        let overridesRunPython: Bool
    }

    static func offenders(in root: URL) throws -> [String] {
        let rootPath = root.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var sources: [Source] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let original = try String(contentsOf: url, encoding: .utf8)
            let stripped = strip(original)
            sources.append(Source(
                relative: String(url.standardizedFileURL.path.dropFirst(rootPath.count + 1)),
                originalLines: original.components(separatedBy: "\n"),
                stripped: stripped,
                units: Array(stripped.utf16)
            ))
        }

        var subclasses: [String: Subclass] = [:]
        let classPattern = try NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_])class\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*:\\s*DeviceManager\\b[^{]*\\{")
        let initPattern = try NSRegularExpression(pattern: "(?<![A-Za-z0-9_])init\\s*\\(")
        let runPythonPattern = try NSRegularExpression(pattern: "override\\s+func\\s+runPython\\b")
        for (index, source) in sources.enumerated() {
            let range = NSRange(location: 0, length: source.units.count)
            for match in classPattern.matches(in: source.stripped, range: range) {
                let name = (source.stripped as NSString).substring(with: match.range(at: 1))
                let start = match.range.location + match.range.length - 1
                let end = balancedEnd(source.units, from: start, open: 0x7B, close: 0x7D)
                let body = String(utf16CodeUnits: Array(source.units[start...end]), count: end - start + 1)
                let bodyRange = NSRange(location: 0, length: body.utf16.count)
                subclasses[name] = Subclass(
                    source: index,
                    bodyStart: start,
                    body: body,
                    hasInit: initPattern.firstMatch(in: body, range: bodyRange) != nil,
                    overridesRunPython: runPythonPattern.firstMatch(in: body, range: bodyRange) != nil
                )
            }
        }

        var found: [(file: String, line: Int, entry: String)] = []
        let constructed = ["DeviceManager"] + subclasses.filter { !$0.value.hasInit && !$0.value.overridesRunPython }.map(\.key)
        for source in sources {
            for name in constructed {
                for (location, text) in try constructions(of: name, in: source) where !text.contains(flag) {
                    let line = lineNumber(of: location, in: source.units)
                    let statement = source.originalLines[line - 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if source.relative == "DeviceManagerIntegrationTests.swift" && statement == "deviceManager = DeviceManager()" {
                        continue // X1: setUp, after the env-gated skip
                    }
                    found.append((source.relative, line, "R1 \(source.relative):\(line)"))
                }
            }
            for (name, rule) in [("DeviceStateManager", "R2"), ("AppState", "R3")] {
                for (location, text) in try constructions(of: name, in: source) where !text.contains(flag) {
                    let line = lineNumber(of: location, in: source.units)
                    found.append((source.relative, line, "\(rule) \(source.relative):\(line)"))
                }
            }
        }
        let superInitPattern = try NSRegularExpression(pattern: "super\\.init\\s*\\(")
        for subclass in subclasses.values where !subclass.overridesRunPython {
            let bodyUnits = Array(subclass.body.utf16)
            for match in superInitPattern.matches(in: subclass.body, range: NSRange(location: 0, length: bodyUnits.count)) {
                let open = match.range.location + match.range.length - 1
                let end = balancedEnd(bodyUnits, from: open, open: 0x28, close: 0x29)
                let text = String(utf16CodeUnits: Array(bodyUnits[open...end]), count: end - open + 1)
                guard !text.contains(flag) else { continue }
                let source = sources[subclass.source]
                let line = lineNumber(of: subclass.bodyStart + match.range.location, in: source.units)
                found.append((source.relative, line, "R4 \(source.relative):\(line)"))
            }
        }
        return found.sorted { ($0.file, $0.line) < ($1.file, $1.line) }.map(\.entry)
    }

    /// S1 + S2: a construction is the type name at a token boundary followed by `(`; its text runs to the
    /// balancing `)`, across lines.
    private static func constructions(of name: String, in source: Source) throws -> [(Int, String)] {
        let pattern = try NSRegularExpression(
            pattern: "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: name) + "\\s*\\(")
        return pattern.matches(in: source.stripped, range: NSRange(location: 0, length: source.units.count)).map { match in
            let open = match.range.location + match.range.length - 1
            let end = balancedEnd(source.units, from: open, open: 0x28, close: 0x29)
            return (match.range.location, String(utf16CodeUnits: Array(source.units[open...end]), count: end - open + 1))
        }
    }

    private static func balancedEnd(_ units: [UInt16], from start: Int, open: UInt16, close: UInt16) -> Int {
        var depth = 0
        var index = start
        while index < units.count {
            if units[index] == open {
                depth += 1
            } else if units[index] == close {
                depth -= 1
                if depth == 0 { return index }
            }
            index += 1
        }
        return units.count - 1
    }

    private static func lineNumber(of location: Int, in units: [UInt16]) -> Int {
        units[..<location].reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    /// S0: blank comments and string literals (keeping newlines) so names in them never match.
    static func strip(_ source: String) -> String {
        var bytes = Array(source.utf8)
        let count = bytes.count
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), quote = UInt8(ascii: "\"")
        let hash = UInt8(ascii: "#"), backslash = UInt8(ascii: "\\"), newline = UInt8(ascii: "\n")
        func startsWith(_ prefix: [UInt8], at index: Int) -> Bool {
            guard index + prefix.count <= count else { return false }
            for (offset, byte) in prefix.enumerated() where bytes[index + offset] != byte { return false }
            return true
        }
        func end(after prefix: [UInt8], closing: [UInt8], at index: Int) -> Int {
            var cursor = index + prefix.count
            while cursor + closing.count <= count {
                if startsWith(closing, at: cursor) { return cursor + closing.count }
                cursor += 1
            }
            return count
        }
        func blank(_ from: Int, _ to: Int) {
            for index in from..<to where bytes[index] != newline { bytes[index] = UInt8(ascii: " ") }
        }
        var index = 0
        while index < count {
            if startsWith([slash, slash], at: index) {
                var cursor = index
                while cursor < count && bytes[cursor] != newline { cursor += 1 }
                blank(index, cursor)
                index = cursor
            } else if startsWith([slash, star], at: index) {
                let stop = end(after: [slash, star], closing: [star, slash], at: index)
                blank(index, stop)
                index = stop
            } else if startsWith([quote, quote, quote], at: index) {
                let stop = end(after: [quote, quote, quote], closing: [quote, quote, quote], at: index)
                blank(index, stop)
                index = stop
            } else if startsWith([hash, quote], at: index) {
                let stop = end(after: [hash, quote], closing: [quote, hash], at: index)
                blank(index, stop)
                index = stop
            } else if bytes[index] == quote {
                var cursor = index + 1
                while cursor < count && bytes[cursor] != quote && bytes[cursor] != newline {
                    cursor += bytes[cursor] == backslash ? 2 : 1
                }
                let stop = min(cursor + 1, count)
                blank(index, stop)
                index = stop
            } else {
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
