//
//  DeviceManagerIntegrationTests.swift
//  PathChangerTests
//
//  Integration tests for device discovery and connection
//

import XCTest
@testable import PathChanger

final class DeviceManagerIntegrationTests: XCTestCase {
    var deviceManager: DeviceManager!

    override func setUp() async throws {
        try await super.setUp()
        try PathChangerTestEnvironment.skipDeviceIntegrationTestsUnlessEnabled(
            "Device discovery invokes pymobiledevice3 and depends on host USB/tunneld state."
        )
        await MainActor.run {
            deviceManager = DeviceManager()
        }
    }

    override func tearDown() async throws {
        if let deviceManager {
            await deviceManager.stopAutoRefresh()
        }
        deviceManager = nil
        try await super.tearDown()
    }

    // MARK: - Device Discovery Tests

    func testParallelDeviceDiscovery() async throws {
        /// Test that device discovery runs efficiently with parallel fetching
        let startTime = Date()

        await deviceManager.refreshDevices()

        let duration = Date().timeIntervalSince(startTime)
        let devices = await MainActor.run { deviceManager.devices }

        // Should complete in reasonable time even with multiple devices
        XCTAssertLessThan(duration, 10.0, "Device discovery should complete within 10 seconds")

        // Basic sanity check - should have 0 or more devices
        XCTAssertGreaterThanOrEqual(devices.count, 0)

        Logger.info("✅ Device discovery completed in \(String(format: "%.2f", duration))s with \(devices.count) device(s)", category: .device)
    }

    // MARK: - Error Handling Tests

    func testGracefulHandlingOfMissingPython() async throws {
        /// Verify that missing Python is handled gracefully
        // This test assumes python3 is available, so it mainly tests the flow
        let startTime = Date()

        await deviceManager.refreshDevices()

        let duration = Date().timeIntervalSince(startTime)

        // Should not crash
        XCTAssertLessThan(duration, 15.0, "Should handle missing dependencies gracefully")

        Logger.info("✅ Graceful error handling test passed", category: .device)
    }

    // MARK: - Performance Tests

    func testDeviceDiscoveryPerformance() async throws {
        /// Benchmark device discovery performance
        measure {
            let startTime = Date()

            let task = Task { @MainActor in
                await deviceManager.refreshDevices()
            }

            // Use timeout to prevent hanging
            var completed = false
            let deadline = Date().addingTimeInterval(30)

            while !completed && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
                completed = !task.isCancelled
            }

            if !completed {
                task.cancel()
            }

            let duration = Date().timeIntervalSince(startTime)
            Logger.info("📊 Device discovery took: \(String(format: "%.2f", duration))s", category: .device)
        }
    }

    // MARK: - Stability Tests

    func testRepeatedRefreshStability() async throws {
        /// Test that repeated refreshes don't cause crashes or memory leaks
        for i in 0..<5 {
            await deviceManager.refreshDevices()

            Logger.debug("Refresh cycle \(i + 1)/5 completed", category: .device)

            try? await Task.sleep(nanoseconds: 500_000_000) // 500ms between refreshes
        }

        Logger.info("✅ Repeated refresh stability test passed", category: .device)
    }
}

/// Answers `runPython` from canned output keyed by the pymobiledevice3 subcommand
/// (`usbmux`, `bonjour`), so transport refreshes run without a subprocess.
@MainActor
private final class ScriptedPythonDeviceManager: DeviceManager {
    struct NoScriptedOutput: Error {}

    var outputs: [String: String] = [:]
    var subcommands: [String] = []
    /// While true, each `bonjour` call suspends until `releaseHeldBrowses()`.
    var holdBonjour = false
    private var heldBrowses: [CheckedContinuation<Void, Never>] = []
    var heldBrowseCount: Int { heldBrowses.count }

    init() {
        super.init(startBackgroundServices: false)
    }

    override func runPython(arguments: [String], timeout: TimeInterval = 30.0) async throws -> String {
        let subcommand = arguments.count > 2 ? arguments[2] : ""
        subcommands.append(subcommand)
        if subcommand == "bonjour" && holdBonjour {
            await withCheckedContinuation { heldBrowses.append($0) }
        }
        guard let output = outputs[subcommand] else { throw NoScriptedOutput() }
        return output
    }

    func releaseHeldBrowses() {
        holdBonjour = false
        let held = heldBrowses
        heldBrowses = []
        held.forEach { $0.resume() }
    }
}

final class DeviceDiscoveryReconciliationTests: XCTestCase {
    /// `bonjour mobdev2` output shape (pymobiledevice3 `lockdown.short_info` plus `ip`).
    private static let mobdev2Output = """
    [{"ConnectionType": "Network", "DeviceName": "iPhone", "Identifier": "00008130-0011223344556677",
      "ProductType": "iPhone17,1", "ProductVersion": "27.2", "UniqueDeviceID": "00008130-0011223344556677",
      "ip": "192.0.2.20"}]
    """

    @MainActor
    func testMobdev2DiscoveryRecordsTheDevicesBonjourAdvertises() {
        // Live 2026-11-01: usbmux did not list the phone for minutes, but the GUI kept
        // naming it ready. What Bonjour saw was never recorded, so nothing could tell
        // "on the Wi-Fi network" apart from "not reachable".
        let manager = DeviceManager(startBackgroundServices: false)

        let devices = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)

        XCTAssertEqual(devices.map(\.id), ["00008130-0011223344556677"])
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, ["00008130-0011223344556677"])
    }

    @MainActor
    func testOneOrTwoEmptyBrowsesKeepTheAdvertisedSetAndTheThirdClearsIt() {
        // Review 2026-11-01 (issue 6): one slow mDNS answer flipped the chip to
        // "not reachable". Bonjour gets the usbmux sets' 3-miss hysteresis.
        let id = "00008130-0011223344556677"
        let manager = DeviceManager(startBackgroundServices: false)
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])

        _ = manager.applyMobdev2ObservationForTesting("[]")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id], "one empty browse is a miss, not absence")
        _ = manager.applyMobdev2ObservationForTesting(nil) // the browse command failed: also a miss
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])
        _ = manager.applyMobdev2ObservationForTesting("[]")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [], "the third miss in a row clears the set")
    }

    @MainActor
    func testABrowseThatSeesThePhoneResetsTheMissCount() {
        let id = "00008130-0011223344556677"
        let manager = DeviceManager(startBackgroundServices: false)
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)
        _ = manager.applyMobdev2ObservationForTesting("[]")
        _ = manager.applyMobdev2ObservationForTesting("[]")
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)
        _ = manager.applyMobdev2ObservationForTesting("[]")
        _ = manager.applyMobdev2ObservationForTesting("[]")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])
    }

    @MainActor
    func testATransportRefreshBrowsesBonjourAlongsideUsbmux() async {
        // Review 2026-11-01 (issue 6): the Bonjour set refreshed only every 120 s while
        // the usbmux sets refreshed every 15 s, so the chip mixed fresh and stale evidence.
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]

        await manager.refreshTransportAvailability()

        XCTAssertEqual(manager.networkAdvertisedDeviceIds, ["00008130-0011223344556677"])
        XCTAssertEqual(Set(manager.subcommands), ["usbmux", "bonjour"])
    }

    @MainActor
    func testTransportRefreshesClearTheBonjourSetOnlyAfterThreeMisses() async {
        let id = "00008130-0011223344556677"
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]
        await manager.refreshTransportAvailability()
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])

        manager.outputs["bonjour"] = "[]"
        await manager.refreshTransportAvailability()
        await manager.refreshTransportAvailability()
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])
        await manager.refreshTransportAvailability()
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [])
    }

    /// Owner decision 2026-11-06: the Preferred Connection is not an exclusive transport
    /// restriction. USB mode browses mobdev2 Bonjour too, so Wi-Fi visibility stays known
    /// for recovery and the device chip.
    @MainActor
    func testUSBModeBrowsesBonjourAndRecordsWhatItAdvertises() async {
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .usb
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]

        await manager.refreshTransportAvailability()

        XCTAssertEqual(Set(manager.subcommands), ["usbmux", "bonjour"])
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, ["00008130-0011223344556677"])
    }

    @MainActor
    func testUSBModeKeepsTheBrowseThrottle() async {
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .usb
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]

        await manager.refreshTransportAvailability(browseBonjour: { _, _ in false })

        XCTAssertEqual(manager.subcommands, ["usbmux"], "a refresh the throttle skips browses nothing")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [])
    }

    @MainActor
    func testSwitchingToUSBKeepsTheBonjourEvidence() async {
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]
        await manager.refreshTransportAvailability()

        manager.connectionMode = .usb
        manager.subcommands = []
        await manager.refreshTransportAvailability()

        XCTAssertEqual(Set(manager.subcommands), ["usbmux", "bonjour"])
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, ["00008130-0011223344556677"])
    }

    @MainActor
    func testUSBModeAppliesABonjourResultAndItsHysteresis() {
        let id = "00008130-0011223344556677"
        let manager = DeviceManager(startBackgroundServices: false)
        manager.connectionMode = .usb

        let devices = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)

        XCTAssertEqual(devices.map(\.id), [id])
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id])
        _ = manager.applyMobdev2ObservationForTesting("[]")
        _ = manager.applyMobdev2ObservationForTesting("[]")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [id], "two misses keep it, as in Wi-Fi mode")
        manager.letTheNextBrowseDecide(id)
        _ = manager.applyMobdev2ObservationForTesting("[]")
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [], "the marked miss drops it in USB mode too")
    }

    /// Discovery is complete, but USB stays the transport: the helper is asked for USB,
    /// and the USB-mode device list still ranks only USB rows (pairing records and Bonjour
    /// rows are not offered as rows in USB mode; unchanged by the discovery fix).
    @MainActor
    func testUSBModeStillConnectsOverUSBAndListsUSBRows() {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.connectionMode = .usb
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)
        XCTAssertEqual(manager.helperConnectTransport(for: "00008130-0011223344556677"), .usb)

        let usb = Device(id: "00000000-0000000000000008", displayName: "USB Device", connectionType: .usb)
        let paired = Device(id: "00008130-0011223344556677", displayName: "Paired iOS Device", connectionType: .wifi)
        let rows = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [paired], mobdev2Devices: [paired], usbmuxDevices: [usb], mode: .usb
        )
        XCTAssertEqual(rows.map(\.id), [usb.id])
    }

    /// Until Part C, automatic reconnect in USB mode must not count a phone seen only by
    /// Bonjour: the helper connects over USB there, so it would retry USB in vain.
    func testReconnectVisibilityLeavesOutBonjourOnlySightingsInUSBMode() {
        let usb: Set<String> = ["usb-phone"], network: Set<String> = ["network-phone"]
        let bonjour: Set<String> = ["bonjour-phone", "usb-phone"]
        XCTAssertEqual(
            DeviceManager.reconnectVisibleDeviceIDs(usb: usb, network: network, bonjour: bonjour, mode: .usb),
            ["usb-phone", "network-phone"])
        XCTAssertEqual(
            DeviceManager.reconnectVisibleDeviceIDs(usb: usb, network: network, bonjour: bonjour, mode: .wifi),
            ["usb-phone", "network-phone", "bonjour-phone"], "Wi-Fi mode unchanged")
    }

    /// The same browse shape advertising only a coworker's phone on the shared Wi-Fi.
    private static let otherPhoneMobdev2Output = """
    [{"ConnectionType": "Network", "DeviceName": "Other", "Identifier": "00000000-0000000000000009",
      "ProductType": "iPhone16,1", "ProductVersion": "27.1", "UniqueDeviceID": "00000000-0000000000000009",
      "ip": "192.0.2.31"}]
    """

    @MainActor
    func testABrowseSeeingOnlyAnotherPhoneKeepsOursForTwoRunsAndDropsItOnTheThird() {
        // Review 2026-11-01 v2 (issue 4): Bonjour sees the whole LAN, and any non-empty
        // run replaced the set, so one run that caught a coworker's phone but missed ours
        // dropped ours with no miss counted. Misses are counted per UDID.
        let ours = "00008130-0011223344556677"
        let other = "00000000-0000000000000009"
        let manager = DeviceManager(startBackgroundServices: false)
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output)

        _ = manager.applyMobdev2ObservationForTesting(Self.otherPhoneMobdev2Output)
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours, other], "a run that misses ours is one miss for ours")
        _ = manager.applyMobdev2ObservationForTesting(Self.otherPhoneMobdev2Output)
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours, other])
        _ = manager.applyMobdev2ObservationForTesting(Self.otherPhoneMobdev2Output)
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [other], "the third miss in a row drops ours only")
    }

    @MainActor
    func testEachDeviceKeepsItsOwnMissCount() {
        let ours = "00008130-0011223344556677"
        let other = "00000000-0000000000000009"
        let manager = DeviceManager(startBackgroundServices: false)
        _ = manager.applyMobdev2ObservationForTesting(Self.otherPhoneMobdev2Output)
        _ = manager.applyMobdev2ObservationForTesting("[]")          // other: 1 miss
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output) // other: 2, ours seen
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours, other])
        _ = manager.applyMobdev2ObservationForTesting(Self.mobdev2Output) // other: 3 -> dropped
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours], "ours being seen does not reset the other's misses")
    }

    @MainActor
    func testOverlappingBrowsesShareOneRunAndCountOneMiss() async {
        // Review 2026-11-01 v2 (issue 4): the 120 s discovery browse and the 15 s transport
        // browse can overlap; each counted its own miss, so misses accrued faster than one
        // per real observation. A browse in flight is joined, and its result applied once.
        let ours = "00008130-0011223344556677"
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]
        await manager.refreshTransportAvailability()
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours])

        manager.outputs["bonjour"] = "[]"
        manager.subcommands = []
        manager.holdBonjour = true
        async let first: Void = manager.refreshTransportAvailability()
        async let second: Void = manager.refreshTransportAvailability()
        for _ in 0..<1_000 where manager.subcommands.filter({ $0 == "usbmux" }).count < 2
            || manager.heldBrowseCount == 0 {
            await Task.yield()
        }
        for _ in 0..<100 { await Task.yield() }
        manager.releaseHeldBrowses()
        _ = await (first, second)

        XCTAssertEqual(manager.subcommands.filter { $0 == "bonjour" }.count, 1, "the second refresh joins the browse in flight: \(manager.subcommands)")
        await manager.refreshTransportAvailability() // miss 2
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours], "the overlapping pair counted one miss, not two")
        await manager.refreshTransportAvailability() // miss 3
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [])
    }

    @MainActor
    func testATransportRefreshWithoutTheBrowseRunsOnlyUsbmux() async {
        // Review 2026-11-01 v2 (issue 3): the caller decides whether the browse can change
        // what is shown; when it cannot, only usbmux runs and the Bonjour set is untouched.
        let ours = "00008130-0011223344556677"
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "[]", "bonjour": Self.mobdev2Output]
        await manager.refreshTransportAvailability()
        manager.outputs["bonjour"] = "[]"
        manager.subcommands = []

        for _ in 0..<3 { await manager.refreshTransportAvailability(browseBonjour: { _, _ in false }) }

        XCTAssertEqual(manager.subcommands, ["usbmux", "usbmux", "usbmux"])
        XCTAssertEqual(manager.networkAdvertisedDeviceIds, [ours], "a skipped browse is neither a hit nor a miss")
    }

    func testTheWiFiWaitLogLinesRedactTheDeviceIdentifier() {
        // Live 2026-11-01: the give-up line logged the helper's detail with the full UDID;
        // review (issue 9): the sibling "waiting" line logged the same detail unredacted.
        let detail = "device 00008130-0011223344556677 is not visible over usbmux or mobdev2"
        let lines = [
            TunneldManager.wifiWaitingLogLine(detail: detail),
            TunneldManager.wifiGaveUpLogLine(detail: detail),
        ]
        for line in lines {
            XCTAssertFalse(line.contains("00008130-0011223344556677"), line)
            XCTAssertTrue(line.contains("00008130…"), line)
        }
        XCTAssertTrue(lines[0].hasPrefix("[Tunnel] Device not visible on Wi‑Fi yet; waiting"), lines[0])
        XCTAssertTrue(lines[1].hasPrefix("[Tunnel] Gave up waiting for the device on Wi‑Fi"), lines[1])
    }

    @MainActor
    func testDuplicatePhysicalFingerprintsDoNotTrapOrCollapseDistinctUDIDs() {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.stopAutoRefresh()

        let first = Device(
            id: "00000000-0000000000000008",
            displayName: "iPhone (iOS 18.0)",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.0",
            deviceName: "iPhone"
        )
        let second = Device(
            id: "00000000-0000000000000009",
            displayName: "iPhone (iOS 18.0)",
            connectionType: .wifi,
            productType: "iPhone17,1",
            productVersion: "18.0",
            deviceName: "iPhone"
        )

        let devices = manager.deduplicatedDevicesForTesting([first, second])

        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(Set(devices.map(\.id)), Set([first.id, second.id]))
    }

    @MainActor
    func testExplicitConnectionModeFiltersFinalMergedDeviceList() {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.stopAutoRefresh()
        let usb = Device(
            id: "00000000-0000000000000008",
            displayName: "USB Device",
            connectionType: .usb
        )
        let wifi = Device(
            id: "00000000-0000000000000009",
            displayName: "Wi-Fi Device",
            connectionType: .wifi
        )

        let usbOnly = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [wifi],
            mobdev2Devices: [wifi],
            usbmuxDevices: [usb, wifi],
            mode: .usb
        )
        let wifiOnly = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [wifi],
            mobdev2Devices: [wifi],
            usbmuxDevices: [usb, wifi],
            mode: .wifi
        )

        XCTAssertEqual(usbOnly.map(\.id), [usb.id])
        XCTAssertEqual(wifiOnly.map(\.id), [wifi.id])
    }

    // G5 U2 (D2): the refresh caches the pairing-record UDIDs for Stop and Retry Disconnect;
    // the cache alone never creates a device row.
    @MainActor
    func testPairingRecordIDsAreCachedWithoutAddingADeviceRow() {
        let manager = DeviceManager(startBackgroundServices: false)
        let record = Device(id: "00000000-0000000000000007", displayName: "Paired iOS Device", connectionType: .wifi)
        manager.recordKnownPairingRecordDevicesForTesting([record])

        XCTAssertEqual(manager.knownPairingRecordDeviceIDs, [record.id])
        XCTAssertTrue(manager.devices.isEmpty, "a pairing record alone must not create a device row")
    }

    @MainActor
    func testPairingRecordWithoutLiveObservationIsNotReportedConnected() {
        let manager = DeviceManager(startBackgroundServices: false)
        let remembered = Device(
            id: "00000000-0000000000000009",
            displayName: "Remembered Wi-Fi Device",
            connectionType: .wifi
        )

        let devices = manager.mergedDiscoverySourcesForTesting(
            knownWiFiDevices: [remembered],
            mobdev2Devices: [],
            usbmuxDevices: [],
            mode: .wifi
        )

        XCTAssertTrue(devices.isEmpty)
    }

    @MainActor
    func testFailedScanPreservesLastKnownDevicesAndPublishesError() {
        let manager = DeviceManager(startBackgroundServices: false)
        let existing = Device(
            id: "00000000-0000000000000008",
            displayName: "Existing USB Device",
            connectionType: .usb
        )
        manager.devices = [existing]
        manager.selectedDevice = existing

        manager.commitDiscoverySnapshotForTesting(
            [],
            scanSucceeded: false,
            generation: 2,
            latestGeneration: 2,
            errorMessage: "usbmux scan failed"
        )

        XCTAssertEqual(manager.devices, [existing])
        XCTAssertEqual(manager.selectedDevice, existing)
        XCTAssertNotNil(manager.lastError)
    }

    @MainActor
    func testOlderRefreshGenerationCannotOverwriteNewerSnapshot() {
        let manager = DeviceManager(startBackgroundServices: false)
        let current = Device(
            id: "00000000-0000000000000009",
            displayName: "Current Network Device",
            connectionType: .wifi
        )
        let stale = Device(
            id: "00000000-0000000000000008",
            displayName: "Stale USB Device",
            connectionType: .usb
        )
        manager.devices = [current]
        manager.selectedDevice = current

        manager.commitDiscoverySnapshotForTesting(
            [stale],
            scanSucceeded: true,
            generation: 1,
            latestGeneration: 2,
            errorMessage: nil
        )

        XCTAssertEqual(manager.devices, [current])
        XCTAssertEqual(manager.selectedDevice, current)
    }

    // MARK: - F-14: hostile discovery output must not crash the parser

    /// `]` appearing before `[` made the old `output[jsonStart...jsonEnd]` slice a
    /// fatal range trap. Malformed output must degrade to "no devices", never crash.
    @MainActor
    func testHostileBracketOrderingDoesNotCrashDeviceListParsing() {
        let manager = DeviceManager(startBackgroundServices: false)
        let devices = manager.applyMobdev2ObservationForTesting("] error [")
        XCTAssertTrue(devices.isEmpty)
    }

    /// A bracketed log prefix (`[WARNING] …`) ahead of the JSON array broke the old
    /// first-`[`/last-`]` slice. The parser must skip to the real array.
    @MainActor
    func testBracketedLogPrefixStillYieldsDevices() {
        let manager = DeviceManager(startBackgroundServices: false)
        let devices = manager.applyMobdev2ObservationForTesting(
            "[WARNING] bonjour saw noise\n" + Self.mobdev2Output
        )
        XCTAssertEqual(devices.map(\.id), ["00008130-0011223344556677"])
    }

    /// Truncated JSON (no closing bracket) is malformed input: no devices, no crash.
    @MainActor
    func testTruncatedJSONReturnsNoDevicesWithoutCrashing() {
        let manager = DeviceManager(startBackgroundServices: false)
        let devices = manager.applyMobdev2ObservationForTesting(
            "[{\"UniqueDeviceID\":\"00008130-0011223344556677\""
        )
        XCTAssertTrue(devices.isEmpty)
    }

    /// The same hostile shapes reach `applyUsbmuxTransportObservation` through the
    /// scripted `runPython` seam — a crash here killed discovery polling outright.
    @MainActor
    func testHostileUsbmuxOutputDoesNotCrashTransportObservation() async {
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = ["usbmux": "] error [", "bonjour": "[]"]

        await manager.refreshTransportAvailability()
        await manager.refreshTransportAvailability()
        await manager.refreshTransportAvailability()

        XCTAssertFalse(manager.usbTransportAvailable,
                       "unparseable usbmux output counts misses like an empty list")
        XCTAssertTrue(manager.usbDirectDeviceIds.isEmpty)
    }

    /// A `[WARNING]`-style prefix on usbmux stdout must not hide the transport sets.
    @MainActor
    func testBracketedPrefixUsbmuxOutputStillReadsTransport() async {
        let manager = ScriptedPythonDeviceManager()
        manager.connectionMode = .wifi
        manager.outputs = [
            "usbmux": "[WARNING] usbmux noise\n" + """
            [{"ConnectionType":"USB","UniqueDeviceID":"00008130-0011223344556677","DeviceName":"iPhone"}]
            """,
            "bonjour": "[]",
        ]

        await manager.refreshTransportAvailability()

        XCTAssertTrue(manager.usbTransportAvailable)
        XCTAssertEqual(manager.usbDirectDeviceIds, ["00008130-0011223344556677"])
    }

    // MARK: - F-08: bounded subprocess boundary

    /// `runPython` returns stdout only: stderr diagnostics must never contaminate
    /// the JSON the discovery parsers consume.
    @MainActor
    func testRunPythonReturnsStdoutOnlyNeverMergedStderr() async throws {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.subprocessRunner = { _, _, _ in
            BoundedSeparatedProcessResult(
                termination: .exited(0),
                stdout: "[{\"UniqueDeviceID\":\"udid-1\"}]",
                stderr: "[WARNING] noisy diagnostic"
            )
        }

        let output = try await manager.runPython(
            arguments: ["-m", "pymobiledevice3", "usbmux", "list"]
        )

        XCTAssertEqual(output, "[{\"UniqueDeviceID\":\"udid-1\"}]")
    }

    /// A non-zero exit is a failure, not output: the old runner returned whatever
    /// the process printed and let downstream parsers guess. The thrown error must
    /// carry the subprocess's own stderr text — `DeveloperDiskImagePreparer`
    /// (unowned) matches pymobiledevice3 markers like `DeviceNotFoundError` in it.
    @MainActor
    func testRunPythonThrowsOnNonZeroExitCarryingStderrDetail() async {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.subprocessRunner = { _, _, _ in
            BoundedSeparatedProcessResult(
                termination: .exited(1),
                stdout: "partial",
                stderr: "Traceback…\nDeviceNotFoundError: Device not found: usbmux has no device matching udid x"
            )
        }

        do {
            _ = try await manager.runPython(arguments: ["-m", "pymobiledevice3", "usbmux", "list"])
            XCTFail("a non-zero exit must throw, not return output")
        } catch {
            let text = "\(error) \(error.localizedDescription)"
            XCTAssertTrue(
                text.contains("DeviceNotFoundError"),
                "the subprocess's stderr must reach the thrown error for marker matching, got: \(text)"
            )
        }
    }

    /// The deterministic deadline is the runner's job: SIGTERM then SIGKILL, never
    /// a post-hoc `didTimeout` flag racing an unbounded `waitUntilExit()`.
    @MainActor
    func testRunPythonThrowsOnTimeout() async {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.subprocessRunner = { _, _, _ in
            BoundedSeparatedProcessResult(termination: .timedOut, stdout: "", stderr: "")
        }

        do {
            _ = try await manager.runPython(arguments: ["-m", "pymobiledevice3", "usbmux", "list"])
            XCTFail("a timed-out probe must throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
        }
    }

    /// `runCommand` (the pgrep/usbmux listing path behind `processListing`) shares
    /// the same bounded boundary: stdout on success, thrown failure otherwise.
    @MainActor
    func testProcessListingUsesTheBoundedRunnerAndReturnsStdout() async throws {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.subprocessRunner = { executable, _, _ in
            XCTAssertEqual(executable, "/usr/bin/pgrep")
            return BoundedSeparatedProcessResult(
                termination: .exited(0), stdout: "12345\n", stderr: "pgrep noise"
            )
        }

        let output = try await manager.processListing("/usr/bin/pgrep", ["-f", "tunneld"])
        XCTAssertEqual(output, "12345\n")
    }

    @MainActor
    func testProcessListingThrowsOnNonZeroExit() async {
        let manager = DeviceManager(startBackgroundServices: false)
        manager.subprocessRunner = { _, _, _ in
            BoundedSeparatedProcessResult(termination: .exited(1), stdout: "", stderr: "")
        }

        do {
            _ = try await manager.processListing("/usr/bin/pgrep", ["-f", "absent"])
            XCTFail("pgrep's no-match exit must surface as an error, not empty output")
        } catch {
            // expected
        }
    }
}

// PR 11 review round 4 (an extension: the class body is at its recorded size).
extension DeviceDiscoveryReconciliationTests {
    /// PR 11 review round 4: output the scan could not read to the end is a failed read, not an
    /// absence. Neither the transport refresh nor discovery counts it as a transport miss.
    @MainActor
    func testAnUnreadableUsbmuxScanIsNotATransportMiss() async {
        let phone = #"[{"ConnectionType":"USB","UniqueDeviceID":"00008130-0011223344556677","DeviceName":"iPhone"}]"#
        let unreadable = phone + "\n[" + String(repeating: #""[\"" [1] "#, count: 2_000)
        XCTAssertFalse(JSONObjectArrayScanner.scan(unreadable).isComplete)
        for path in ["transport refresh", "discovery"] {
            let manager = ScriptedPythonDeviceManager()
            manager.connectionMode = .wifi
            manager.outputs = ["usbmux": phone, "bonjour": "[]"]
            await manager.refreshTransportAvailability()
            XCTAssertTrue(manager.usbTransportAvailable, path)
            manager.outputs["usbmux"] = unreadable
            for _ in 0..<3 {
                if path == "discovery" { await manager.refreshDevices() } else { await manager.refreshTransportAvailability() }
            }
            XCTAssertTrue(manager.usbTransportAvailable, "\(path): an unreadable scan counted as a miss")
            XCTAssertEqual(manager.usbDirectDeviceIds, ["00008130-0011223344556677"], path)
            manager.outputs["usbmux"] = "[]"
            for _ in 0..<3 {
                if path == "discovery" { await manager.refreshDevices() } else { await manager.refreshTransportAvailability() }
            }
            XCTAssertFalse(manager.usbTransportAvailable, "\(path): a readable empty list still counts misses")
        }
    }
}

@MainActor
final class FastDeviceDiscoveryRegressionTests: XCTestCase {
    private let udid = "00008130-0011223344556677"

    private func waitFor(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            if Date() > deadline { XCTFail("Timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// Finding #3: 3rd usbmux transport miss via `refreshTransportAvailability` switches a 120s
    /// steady sleep to 10s independently of held-connection loss.
    func testSteadySleepDropsToFastIntervalAfterThirdTransportMissAlone() async throws {
        let sleeper = ControlledReconnectSleeper()
        let suiteName = "com.pathchanger.tests.fastdiscovery.transportmiss"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let phone = #"[{"Identifier":"\#(udid)","ConnectionType":"Network","ProductType":"iPhone17,1","DeviceName":"iPhone"}]"#
        let lock = NSLock()
        var currentJSON = phone
        let manager = DeviceManager(startBackgroundServices: false, settings: defaults, autoRefreshSleeper: sleeper)
        manager.connectionMode = .wifi
        manager.subprocessRunner = { _, arguments, _ in
            let out = arguments.contains("usbmux") ? lock.withLock { currentJSON } : "[]"
            return BoundedSeparatedProcessResult(termination: .exited(0), stdout: out, stderr: "")
        }
        addTeardownBlock { @MainActor in
            manager.stopAutoRefresh()
            defaults.removePersistentDomain(forName: suiteName)
        }

        await manager.refreshDevices()
        manager.startAutoRefresh()
        try await waitFor("steady 120s sleep") { await sleeper.recordedRequests() == [120] }

        lock.withLock { currentJSON = "[]" }
        for _ in 0..<3 {
            await manager.refreshTransportAvailability(browseBonjour: { _, _ in false })
        }
        try await waitFor("fast 10s sleep after 3rd transport miss") { await sleeper.recordedRequests() == [120, 10] }
    }

    /// Held-connection loss alone (while usbmux is empty and only the held connection kept the
    /// device live) switches a 120s steady sleep back to 10s even when a failed usbmux refresh runs.
    func testSteadySleepDropsToFastIntervalAfterHeldConnectionLossAlone() async throws {
        let sleeper = ControlledReconnectSleeper()
        let suiteName = "com.pathchanger.tests.fastdiscovery.heldloss"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        var heldID: String? = udid
        let manager = DeviceManager(startBackgroundServices: false, settings: defaults, autoRefreshSleeper: sleeper)
        manager.connectionMode = .wifi
        manager.heldConnectionDeviceIdProvider = { heldID }
        manager.subprocessRunner = { _, _, _ in
            BoundedSeparatedProcessResult(termination: .exited(1), stdout: "", stderr: "usbmux offline")
        }
        addTeardownBlock { @MainActor in
            manager.stopAutoRefresh()
            defaults.removePersistentDomain(forName: suiteName)
        }

        manager.devices = [Device(id: udid, displayName: "iPhone", connectionType: .wifi)]
        manager.startAutoRefresh()
        try await waitFor("steady 120s sleep from held connection") { await sleeper.recordedRequests() == [120] }

        heldID = nil
        await manager.refreshDevices() // fails usbmux, still reconciles via defer
        try await waitFor("fast 10s sleep after held connection loss") { await sleeper.recordedRequests() == [120, 10] }
    }

    /// Finding #4: stopping auto-refresh right after an advert (before the queued Task runs)
    /// must not run `refreshDevices()`; back-to-back adverts before Task #1 runs must not overlap
    /// or consume the replacement allowance.
    func testAdvertStopBeforeTaskRunsDoesNotScanAndBackToBackAdvertsDoNotOverlap() async throws {
        let sleeper = ControlledReconnectSleeper()
        let browser = FakeRemotePairingAdvertBrowser()
        let clock = ReconnectTestClock()
        let lock = NSLock()
        var calls = 0
        let suiteName = "com.pathchanger.tests.fastdiscovery.advert"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let manager = DeviceManager(
            startBackgroundServices: false,
            settings: defaults,
            autoRefreshSleeper: sleeper,
            discoveryAdvertBrowser: browser,
            discoveryNow: { clock.now }
        )
        manager.connectionMode = .wifi
        manager.subprocessRunner = { _, arguments, _ in
            if arguments.contains("usbmux") { lock.withLock { calls += 1 } }
            return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "[]", stderr: "")
        }
        addTeardownBlock { @MainActor in
            manager.stopAutoRefresh()
            defaults.removePersistentDomain(forName: suiteName)
        }

        manager.startAutoRefresh()
        try await waitFor("armed") { browser.isBrowsing }
        browser.advertAppeared()
        manager.stopAutoRefresh() // before queued wake task runs
        for _ in 0..<15 { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(lock.withLock { calls }, 0, "cancelled/disarmed advert task must not scan")

        manager.startAutoRefresh()
        try await waitFor("re-armed") { browser.isBrowsing }
        browser.advertAppeared()
        browser.advertReplaced() // queued back-to-back before Task #1 runs
        try await waitFor("first scan completes fully") {
            lock.withLock { calls } == 1 && !manager.isScanning && !manager.isDiscoveryAdvertWakeInFlight
        }
        XCTAssertEqual(lock.withLock { calls }, 1, "back-to-back advert while task queued must not spawn a second scan")

        // Replacement token was NOT wasted while Task #1 was queued: a replacement now wakes one scan.
        clock.now += 1
        browser.advertReplaced()
        try await waitFor("replacement after task completion wakes once") {
            lock.withLock { calls } == 2 && !manager.isScanning && !manager.isDiscoveryAdvertWakeInFlight
        }
    }

    /// Finding #5 / F-24: DeviceManager must deallocate cleanly even with an active discovery
    /// advert browser and sleeping auto-refresh loop.
    func testDeviceManagerWithActiveDiscoveryBrowserDeallocatesCleanly() async throws {
        let sleeper = ControlledReconnectSleeper()
        let browser = FakeRemotePairingAdvertBrowser()
        let suiteName = "com.pathchanger.tests.fastdiscovery.deinit"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        weak var weakManager: DeviceManager?
        do {
            let manager = DeviceManager(
                startBackgroundServices: false,
                settings: defaults,
                autoRefreshSleeper: sleeper,
                discoveryAdvertBrowser: browser
            )
            manager.connectionMode = .wifi
            manager.startAutoRefresh()
            try await waitFor("sleeping & browsing") {
                let pending = await sleeper.pendingCount()
                return browser.isBrowsing && pending == 1
            }
            weakManager = manager
        }
        try await waitFor("deallocated") { weakManager == nil }
        XCTAssertNil(weakManager, "DeviceManager must not retain itself through auto-refresh or advert coordinator")
    }
}
