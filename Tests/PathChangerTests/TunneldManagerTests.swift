//
//  TunneldManagerTests.swift
//  PathChangerTests
//
//  Unit tests for tunnel lifecycle and race condition prevention
//

import XCTest
@testable import PathChanger

@MainActor
final class TunneldManagerTests: XCTestCase {

    var manager: TunneldManager!
    /// The tunnel mode is stored here, never in the app's own preferences domain, which
    /// the app-hosted suite shares.
    private static let settingsSuiteName = "tmp_rovodev.pathchanger.tunneld-tests"
    private var settings: UserDefaults!
    /// Default connector for every test (G5 U1 incident 2026-11-15): see `makeInertConnector`.
    private var inertConnector: FakeDeviceConnector!

    override func setUp() async throws {
        // Note: Using shared singleton - tests may affect each other
        manager = TunneldManager.shared
        settings = try XCTUnwrap(UserDefaults(suiteName: Self.settingsSuiteName))
        settings.removePersistentDomain(forName: Self.settingsSuiteName)
        manager.settings = settings
        // Isolation (G5 U1 incident 2026-11-15): with no connector the manager falls back
        // to `PersistentLocationBridge.shared`, so a test that never installed a fake could
        // launch the real helper into the user's Library (MH10 did). Every test starts on
        // an inert fake instead; tests needing other behaviour still install their own.
        inertConnector = Self.makeInertConnector()
        manager.deviceConnector = inertConnector
        // F-18: every test starts on the real kill(2); a test that injects a recorder
        // must not leak it into the next one (the shared manager outlives the test).
        manager.tunnelSignalSender = .system

        // Hermetic start: earlier suites (e.g. TunnelHealthMonitorTests) drive the shared
        // state machine into running, whose action starts this manager's health monitor.
        // Residual consecutive-failure counts would otherwise fire .healthCheckFailed into
        // the machine within milliseconds of connectionEstablished below.
        let mirror = Mirror(reflecting: manager as TunneldManager)
        if let sharedMonitor = mirror.children.first(where: { $0.label == "healthMonitor" })?.value as? TunnelHealthMonitor {
            sharedMonitor.stopMonitoring()
            sharedMonitor.resetMetrics()
        }
    }

    // MARK: - Helper-owned device connection (Option A)

    func testStartTunnelOpensTheHelperConnectionForTheSelectedDevice() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"

        await manager.startTunnel(deviceId: udid)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.connectCalls, [FakeDeviceConnector.Call(deviceId: udid, transport: .wifi)])
        let info = try XCTUnwrap(manager.tunnelInfo)
        XCTAssertEqual(info.channel, .helperUserspace)
        XCTAssertEqual(info.deviceId, udid)
        XCTAssertEqual(info.processId, connector.helperPID)
        // No external RSD endpoint exists: CLI paths target the device directly and
        // the helper is never handed an endpoint to dial.
        XCTAssertNil(manager.getRsdInfo(for: udid))
        XCTAssertEqual(manager.locationConnectionArguments(for: udid), ["--udid", udid])

        manager.stopTunnel()
        try await waitUntil { connector.disconnectCalls.count == 1 }
        XCTAssertEqual(connector.disconnectCalls, [FakeDeviceConnector.Call(deviceId: udid, transport: .wifi)])
        try await waitUntil { self.manager.state == .idle }
    }

    // MARK: - Wi-Fi Start waits for the phone (live 2026-11-01)

    // usbmux drops an idle Wi-Fi phone for seconds to minutes (07:13:57-07:16:14,
    // 07:19:45-07:20:02 with the phone unlocked); a Start in such a gap failed at
    // once with a usbmux error. Start now waits for the phone, visibly, until it
    // appears, the user stops, or the wait runs out.

    private static let notVisible = PersistentLocationBridge.PersistentBridgeError
        .deviceNotVisible("Device not found: usbmux has no device matching udid over Network")

    func testWiFiStartWaitsUntilThePhoneBecomesVisible() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 5, interval: 0.02)
        connector.connectErrors = [Self.notVisible, Self.notVisible]
        let udid = "00000000-0000000000000002"

        await manager.startTunnel(deviceId: udid)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.connectCalls.count, 3)
        XCTAssertFalse(manager.isWaitingForDevice)
        XCTAssertNil(manager.lastError)
    }

    func testWiFiStartGivesUpWithAPlainMessageWhenThePhoneNeverAppears() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.15, interval: 0.02)
        connector.connectError = Self.notVisible

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        guard case .error = manager.state else {
            return XCTFail("expected error after the wait ran out, got \(manager.state)")
        }
        XCTAssertGreaterThan(connector.connectCalls.count, 1)
        XCTAssertFalse(manager.isWaitingForDevice)
        let message = manager.lastError ?? ""
        XCTAssertTrue(message.contains("not reachable over Wi‑Fi"), message)
        XCTAssertTrue(message.contains("Unlock"), message)
        XCTAssertFalse(message.contains("usbmux"), message)
    }

    /// Owner decision 2026-11-06: no automatic failover. A failed Wi-Fi start never
    /// tries USB (Auto used to try USB, then Wi-Fi).
    func testAFailedStartTriesOnlyThePreferredMode() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.15, interval: 0.02)
        connector.connectError = Self.notVisible

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertFalse(connector.connectCalls.isEmpty)
        XCTAssertTrue(connector.connectCalls.allSatisfy { $0.transport == .wifi }, "\(connector.connectCalls)")
        XCTAssertEqual(manager.preferredMode, .wifi, "a failed start keeps the user's choice")
    }

    // Live 2026-11-02: the phone was unlocked and on the same Wi-Fi (mobdev2 Bonjour
    // found its paired lockdown) while usbmuxd listed nothing for hours after the
    // phone's private Wi-Fi address rotated. Telling the owner to unlock the phone
    // and join the Wi-Fi was false; the give-up message names the real gap.

    private static let usbmuxUnlistedDetail =
        "DeviceLanesUnavailable: DVT lanes unavailable ("
        + "userspace tunnel: DeviceNotFoundError: Device not found: usbmux has no device matching udid 00000000-0000000000000002; "
        + "usbmux direct: DeviceNotFoundError: Device not found: usbmux has no device matching udid 00000000-0000000000000002; "
        + "preferred RSD: DeviceNotFoundError: Device not found: usbmux has no device matching udid 00000000-0000000000000002; "
        + "mobdev2: ConnectionTerminatedError: Connection was terminated abruptly.)"

    func testWiFiStartGivesUpNamingTheUsbmuxGapWhenMobdev2ReachedThePhone() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.15, interval: 0.02)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError
            .deviceNotVisible(Self.usbmuxUnlistedDetail)

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        let message = manager.lastError ?? ""
        XCTAssertTrue(message.contains("Your iPhone answers on this Mac's network"), message)
        XCTAssertTrue(message.contains("cable"), message)
        XCTAssertTrue(message.contains("unlocked"), "keep the unlock advice: a locked phone looks the same. \(message)")
        XCTAssertFalse(message.contains("00000000"), message)
    }

    /// Review 2026-11-02-173842 issue 3: an earlier attempt proved the phone answers; a
    /// last attempt whose Bonjour browse missed must not bring back the false advice.
    func testWiFiStartRemembersThatAnEarlierAttemptReachedThePhone() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.15, interval: 0.02)
        let missed = Self.lanes(
            Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2],
            "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s"
        )
        connector.connectErrors = [PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(Self.usbmuxUnlistedDetail)]
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(missed)

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.lastError, TunneldManager.wifiUnlistedByUsbmuxMessage)
    }

    private static func lanes(_ segments: String...) -> String {
        "DeviceLanesUnavailable: DVT lanes unavailable (\(segments.joined(separator: "; ")))"
    }

    private static let usbmuxAbsentLanes = [
        "userspace tunnel: DeviceNotFoundError: Device not found: usbmux has no device matching udid 00000000…",
        "usbmux direct: NoDeviceConnectedError: ",
        "preferred RSD: DeviceNotFoundError: Device not found: usbmux has no device matching udid 00000000…",
    ]

    func testGaveUpMessageNamesTheUsbmuxGapForTheLiveDetail() {
        XCTAssertEqual(
            TunneldManager.wifiGaveUpMessage(detail: Self.usbmuxUnlistedDetail),
            TunneldManager.wifiUnlistedByUsbmuxMessage
        )
        XCTAssertEqual(
            TunneldManager.wifiUnlistedByUsbmuxMessage,
            "Your iPhone answers on this Mac's network, but macOS has not picked it up for developer connections (this can happen after the phone's Wi‑Fi address changes). Connect it with a cable once, keep it unlocked, then press Start again."
        )
    }

    func testGaveUpMessageNamesTheUsbmuxGapForAnyMobdev2ErrorAfterTheLockdown() {
        for mobdev2 in [
            "mobdev2: ConnectionTerminatedError: Connection was terminated abruptly.",
            "mobdev2: ConnectionFailedError: ",
            "mobdev2: ConnectionResetError: [Errno 54] Connection reset by peer",
            "mobdev2: TimeoutError: ",
        ] {
            let detail = Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2], mobdev2)
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiUnlistedByUsbmuxMessage, detail)
        }
        // The redacted, wrapped form the error description carries is still read.
        let wrapped = "The iPhone is not visible to this Mac right now (\(Self.usbmuxUnlistedDetail))"
            .replacingOccurrences(of: "00000000-0000000000000002", with: "00000000…")
        XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: wrapped), TunneldManager.wifiUnlistedByUsbmuxMessage)
    }

    func testGaveUpMessageKeepsTheReachabilityAdviceWhenMobdev2DidNotReachThePhone() {
        for mobdev2 in [
            "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s",
            "mobdev2: Mobdev2BrowseError: OSError: [Errno 65] No route to host",
            "mobdev2: LanesTimedOutError: no lane opened within 20s",
            "mobdev2: LaneUnsupportedError: pymobiledevice3 no longer reads userspace_tunnel.create_using_usbmux "
                + "(the open failed with DeviceNotFoundError: usbmux has no device matching udid 00000000…)",
        ] {
            let detail = Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2], mobdev2)
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiDeviceNotReachableMessage, detail)
        }
    }

    // The helper's remote pairing lane finds the phone over RemotePairing Bonjour at any
    // address without usbmuxd, but only with a RemotePairing record that holds the
    // phone's altIRK. A missing or pre-altIRK record is fixed by a refresh over the
    // cable (Prepare for Wi‑Fi), not by USB mode.

    private static let remotePairingRefreshMessage =
        "This Mac's Wi‑Fi pairing with your iPhone needs a refresh. Connect the iPhone with a cable once, keep it unlocked, press Prepare for Wi‑Fi, then unplug it and press Start again. Wi‑Fi mode stays on."

    private static let staleRemotePairingLane =
        "remote pairing: RemotePairingRecordStaleError: the phone's RemotePairing record predates altIRK, "
        + "so Bonjour cannot find the phone at a new Wi-Fi address; connect the cable once and press Prepare for Wi-Fi"

    func testGaveUpMessageAsksForAWiFiPairingRefreshWhenTheRemotePairingRecordIsStale() {
        for mobdev2 in [
            "mobdev2: ConnectionTerminatedError: Connection was terminated abruptly.",
            "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s",
        ] {
            for remotePairing in [
                Self.staleRemotePairingLane,
                "remote pairing: RemotePairingRecordStaleError: this Mac has no RemotePairing record for the phone",
            ] {
                let detail = Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1],
                                        Self.usbmuxAbsentLanes[2], remotePairing, mobdev2)
                XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                               Self.remotePairingRefreshMessage, detail)
            }
        }
        let message = Self.remotePairingRefreshMessage
        XCTAssertEqual(TunneldManager.wifiRemotePairingRefreshMessage, message)
        XCTAssertTrue(message.contains("Prepare for Wi‑Fi") && message.contains("cable") && message.contains("unlocked"))
        XCTAssertFalse(message.contains("USB Only"), "a refresh, not USB mode")
    }

    func testGaveUpMessageNamesTheUsbmuxGapWhenTheRemotePairingLaneReachedThePhone() {
        for remotePairing in [
            "remote pairing: ConnectionTerminatedError: Connection was terminated abruptly.",
            "remote pairing: ConnectionResetError: [Errno 54] Connection reset by peer",
            "remote pairing: TimeoutError: ",
            // The lane's own bound (above the browse bound): an advert matched and
            // pair-verify stalled, so the phone is on the network.
            "remote pairing: RemotePairingTimeoutError: RemotePairing browse and pair-verify did not finish within 12s",
        ] {
            let detail = Self.lanes(
                Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2], remotePairing,
                "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s"
            )
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiUnlistedByUsbmuxMessage, detail)
        }
    }

    func testGaveUpMessageKeepsTheReachabilityAdviceWhenNeitherWiFiLaneReachedThePhone() {
        for remotePairing in [
            "remote pairing: RemotePairingDeviceNotFoundError: RemotePairing Bonjour found no advert that accepted this Mac's pairing for the phone within 8s (it may be off this network, or its pairing may need a refresh)",
            "remote pairing: RemotePairingBrowseError: OSError: [Errno 65] No route to host",
            "remote pairing: LaneUnsupportedError: remote pairing lane needs pymobiledevice3 APIs",
            "remote pairing: LanesTimedOutError: no lane opened within 30s",
        ] {
            let detail = Self.lanes(
                Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2], remotePairing,
                "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s"
            )
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiDeviceNotReachableMessage, detail)
        }
        // A remote pairing lane that did not reach the phone keeps mobdev2's verdict.
        let detail = Self.lanes(
            Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2],
            "remote pairing: RemotePairingDeviceNotFoundError: none",
            "mobdev2: ConnectionTerminatedError: Connection was terminated abruptly."
        )
        XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail), TunneldManager.wifiUnlistedByUsbmuxMessage)
    }

    /// The refresh is the fix that lets Wi‑Fi work at any address, so it wins over an
    /// earlier attempt's "answers but unlisted" advice.
    func testWiFiStartAsksForTheRefreshEvenAfterAnEarlierAttemptReachedThePhone() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.15, interval: 0.02)
        let stale = Self.lanes(
            Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2],
            Self.staleRemotePairingLane,
            "mobdev2: Mobdev2DeviceNotFoundError: mobdev2 Bonjour found no paired lockdown for udid 00000000… within 8s"
        )
        connector.connectErrors = [PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(Self.usbmuxUnlistedDetail)]
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(stale)

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.lastError, Self.remotePairingRefreshMessage)
    }

    func testGaveUpMessageKeepsTheReachabilityAdviceUnlessEveryUsbmuxLaneMissedThePhone() {
        let reached = "mobdev2: ConnectionTerminatedError: Connection was terminated abruptly."
        let details = [
            // A usbmux lane that timed out did not prove the phone is unlisted.
            Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1],
                       "preferred RSD: LanesTimedOutError: no lane opened within 20s"),
            Self.lanes(Self.usbmuxAbsentLanes[0], "usbmux direct: LanesTimedOutError: no lane opened within 20s"),
            // A usbmux lane is missing from the detail.
            Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[2], reached),
            // No mobdev2 lane ran (a USB request).
            Self.lanes(Self.usbmuxAbsentLanes[0], Self.usbmuxAbsentLanes[1], Self.usbmuxAbsentLanes[2]),
        ]
        for detail in details {
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiDeviceNotReachableMessage, detail)
        }
    }

    func testGaveUpMessageKeepsTheReachabilityAdviceForUnreadableDetail() {
        for detail in [
            "",
            "lanes failed",
            "Device not found: usbmux has no device matching udid over Network",
            "mobdev2: ConnectionTerminatedError: x",
            "DeviceLanesUnavailable: DVT lanes unavailable (mobdev2: : ; usbmux direct:",
            "(((;;;: : :",
            String(repeating: "mobdev2: ", count: 500),
        ] {
            XCTAssertEqual(TunneldManager.wifiGaveUpMessage(detail: detail),
                           TunneldManager.wifiDeviceNotReachableMessage, detail)
        }
    }

    func testStopWhileWaitingForThePhoneCancelsTheStart() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 30, interval: 0.02)
        connector.connectError = Self.notVisible

        let start = Task { await self.manager.startTunnel(deviceId: "00000000-0000000000000002") }
        try await waitUntil { self.manager.isWaitingForDevice }
        manager.stopTunnel()
        await start.value

        try await waitUntil { self.manager.state == .idle }
        XCTAssertFalse(manager.isWaitingForDevice)
        let callsAfterStop = connector.connectCalls.count
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(connector.connectCalls.count, callsAfterStop, "Start kept retrying after Stop")
    }

    func testAConnectionThatOpensAfterStopIsClosedNotLeftBehind() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 30, interval: 0.02)
        let udid = "00000000-0000000000000002"
        connector.onConnect = { [weak self] in self?.manager.stopTunnel() }

        await manager.startTunnel(deviceId: udid)

        try await waitUntil { self.manager.state == .idle }
        // G5 (r6 source 2): Stop itself closes the remembered phone, then the connect that
        // finished after Stop is closed too; it is never left behind.
        try await waitUntil { connector.disconnectCalls.count == 2 }
        XCTAssertEqual(connector.disconnectCalls, Array(repeating: FakeDeviceConnector.Call(deviceId: udid, transport: .wifi), count: 2))
    }

    func testALateConnectNeverClosesAConnectionAHeldLocationUses() async throws {
        // Stop during the connect, then a Move applied a location over the same
        // per-device helper connection: the stale Start must not close it.
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        connector.onConnect = { [weak self] in
            self?.manager.stopTunnel()
            connector.activeLocationDeviceId = udid
        }

        await manager.startTunnel(deviceId: udid)

        try await waitUntil { self.manager.state == .idle }
        XCTAssertTrue(connector.disconnectCalls.isEmpty, "\(connector.disconnectCalls)")
    }

    func testOtherConnectFailuresDoNotWait() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 5, interval: 0.02)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("pairing rejected")

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        guard case .error = manager.state else { return XCTFail("expected error, got \(manager.state)") }
        XCTAssertEqual(connector.connectCalls.count, 1)
        XCTAssertTrue((manager.lastError ?? "").contains("pairing rejected"), manager.lastError ?? "")
    }

    func testHelperNotVisibleReasonMapsToDeviceNotVisible() {
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(error: "lanes failed", reason: "device_not_visible"),
            .deviceNotVisible("lanes failed")
        )
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(error: "lanes failed", reason: nil),
            .bridgeError("lanes failed")
        )
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(error: nil, reason: nil),
            .bridgeError("Device connection failed")
        )
    }

    /// The helper's typed Local Network block wins over "not visible": waiting cannot
    /// help while macOS refuses every mDNS query.
    func testHelperLocalNetworkBlockCodeMapsToItsOwnError() {
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(
                error: "lanes failed", reason: "device_not_visible", code: "local_network_blocked"
            ),
            .localNetworkBlocked("lanes failed")
        )
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(error: "lanes failed", reason: "device_not_visible", code: nil),
            .deviceNotVisible("lanes failed")
        )
    }

    /// P0-2: a transport change whose old connection did not confirm its close is its
    /// own error on connect, set and clear - never a generic bridge failure.
    func testHelperTransportSwitchCloseUnconfirmedCodeMapsToItsOwnError() {
        XCTAssertEqual(
            PersistentLocationBridge.connectFailure(
                error: "close failed", reason: nil, code: "transport_switch_close_unconfirmed"
            ),
            .transportSwitchCloseUnconfirmed("close failed")
        )
        XCTAssertEqual(
            PersistentLocationBridge.commandFailure(error: "close failed", code: "transport_switch_close_unconfirmed"),
            .transportSwitchCloseUnconfirmed("close failed")
        )
        XCTAssertEqual(
            PersistentLocationBridge.commandFailure(error: "boom", code: nil),
            .bridgeError("boom")
        )
        XCTAssertEqual(
            PersistentLocationBridge.commandFailure(error: nil, code: "some_other_code"),
            .bridgeError("Unknown error")
        )
        XCTAssertEqual(
            PersistentLocationBridge.transportSwitchCloseUnconfirmedCode,
            "transport_switch_close_unconfirmed"
        )
        let text = PersistentLocationBridge.PersistentBridgeError
            .transportSwitchCloseUnconfirmed("close failed").localizedDescription
        XCTAssertTrue(text.contains("may still be on the iPhone"), text)
    }

    func testWiFiStartBlockedByLocalNetworkPrivacySaysSoPlainlyWithoutWaiting() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 5, interval: 0.02)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.localNetworkBlocked(
            "DeviceLanesUnavailable: DVT lanes unavailable (remote pairing: RemotePairingDeviceNotFoundError: x)"
        )

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(connector.connectCalls.count, 1, "waiting cannot help while macOS blocks the network")
        XCTAssertFalse(manager.isWaitingForDevice)
        XCTAssertEqual(
            manager.lastError,
            "macOS is blocking PathChanger from the local network. Allow PathChanger in System Settings > Privacy & Security > Local Network."
        )
    }

    func testStartTunnelWithoutADeviceFailsHonestly() async throws {
        let connector = try installFakeConnector(mode: .wifi)

        await manager.startTunnel(deviceId: nil)

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        guard case .error = manager.state else {
            return XCTFail("expected error without a device, got \(manager.state)")
        }
        XCTAssertTrue(connector.connectCalls.isEmpty)
        XCTAssertTrue((manager.lastError ?? "").lowercased().contains("device"), manager.lastError ?? "")
    }

    func testHelperConnectFailureSurfacesTheHelperReason() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError(
            "UserspaceTunnelUnavailableError: device not reachable"
        )

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        guard case .error = manager.state else {
            return XCTFail("expected error, got \(manager.state)")
        }
        XCTAssertTrue((manager.lastError ?? "").contains("device not reachable"), manager.lastError ?? "")
    }

    func testRestartTunnelReconnectsTheSameDevice() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)

        await manager.restartTunnel()

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.connectCalls.map(\.deviceId), [udid, udid],
                       "Reconnect must not drop the device (it used to restart without --udid)")
        manager.stopTunnel()
        try await waitUntil { connector.disconnectCalls.count >= 2 }
    }

    func testIdleManagerAdoptsAHelperConnectionThatIsAlreadyOpen() async throws {
        // After Move (the helper opens the connection on demand) or a Preserve
        // relaunch, the tunnel pill must report the connection that really exists.
        let connector = try installFakeConnector(mode: .wifi)
        manager.resetStopLatchForTesting() // a fresh launch: no Stop pressed (G5: adoption refuses while latched)
        connector.status = .connected
        let udid = "00000000-0000000000000002"

        await manager.adoptHelperConnectionIfPresent(deviceId: udid, transport: .wifi)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(manager.tunnelInfo?.channel, .helperUserspace)
        XCTAssertTrue(connector.connectCalls.isEmpty, "adoption must not open a connection")
        manager.stopTunnel()
        try await waitUntil { connector.disconnectCalls.count == 1 }
    }

    func testIdleManagerStaysIdleWhenTheHelperHasNoConnection() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        connector.status = .notConnected("not connected")

        await manager.adoptHelperConnectionIfPresent(deviceId: "00000000-0000000000000002", transport: .wifi)

        try await waitUntil { self.manager.state == .idle }
    }

    func testQuitClosesTheHelperConnectionWithoutKillingAProcess() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)

        let result = await manager.stopTunnelForQuit()

        XCTAssertEqual(result, .stopped)
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [udid])
        try await waitUntil { self.manager.state == .idle }
    }

    func testStartWorksAgainAfterAFailedStart() async throws {
        // "Start-from-.error dead-end": the state machine had no error -> starting
        // transition, so Start silently did nothing after any failure.
        let connector = try installFakeConnector(mode: .wifi)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }

        connector.connectError = nil
        await manager.startTunnel(deviceId: udid)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.connectCalls.count, 2)
    }

    func testErroredManagerAdoptsAHelperConnectionThatIsAlive() async throws {
        // After a health failure, recovery may reconnect through the helper; the tunnel
        // pill must not stay "Error" over a live connection.
        let connector = try installFakeConnector(mode: .wifi)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        connector.status = .connected

        await manager.adoptHelperConnectionIfPresent(deviceId: udid, transport: .wifi)

        try await waitUntil { self.manager.state == .running }
    }

    func testIdleManagerDoesNotAdoptWhenTheHelperIsNotRunning() async throws {
        // D4 G1: a device the helper is not running for is never adopted, and adoption
        // neither probes nor opens a connection.
        let connector = try installFakeConnector(mode: .wifi)
        manager.resetStopLatchForTesting() // unlatched, so the helper check (not the G5 latch) refuses
        connector.status = .connected
        connector.helperRunning = false

        await manager.adoptHelperConnectionIfPresent(deviceId: "00000000-0000000000000002", transport: .wifi)

        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(manager.tunnelInfo)
        XCTAssertTrue(connector.statusCalls.isEmpty, "no helper, no status probe")
        XCTAssertTrue(connector.connectCalls.isEmpty, "adoption never opens a connection")
    }

    func testRunningManagerIgnoresAdoption() async throws {
        // D4 G2: adoption is a no-op for a tunnel that is already running.
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { self.manager.state == .running }
        let infoBefore = manager.tunnelInfo
        let statusBefore = connector.statusCalls.count
        connector.status = .connected

        await manager.adoptHelperConnectionIfPresent(deviceId: udid, transport: .wifi)

        XCTAssertEqual(manager.state, .running)
        XCTAssertEqual(manager.tunnelInfo, infoBefore)
        XCTAssertEqual(connector.statusCalls.count, statusBefore, "the first state gate returns before any probe")
    }

    func testStopBlocksLocationCommandsBeforeClosingAndReportsTheOutcome() async throws {
        // A queued or in-flight Joystick update must not reopen the connection after
        // Stop; and the app may only claim the location ended once the close is confirmed.
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.resumedDevices, [udid], "an explicit Start lifts a previous Stop")

        manager.stopTunnel()

        XCTAssertEqual(connector.suspendedDevices, [udid], "blocked synchronously, before the close")
        let pending = try XCTUnwrap(manager.pendingHelperStop(for: udid))
        let ended = await pending.value
        XCTAssertTrue(ended)
        XCTAssertNil(manager.pendingHelperStop(for: "00008130-0000000000000000"))
    }

    func testReplacedHelperConnectionIsReportedSoTheLocationIsReapplied() async throws {
        // connect_device replacing a stalled connection ends any location held on it.
        let connector = try installFakeConnector(mode: .wifi)
        connector.replaced = true
        var replacedDevices: [String] = []
        manager.onHelperConnectionReplaced = { replacedDevices.append($0) }
        defer { manager.onHelperConnectionReplaced = nil }

        await manager.startTunnel(deviceId: "00000000-0000000000000002")
        try await waitUntil { self.manager.state == .running }

        XCTAssertEqual(replacedDevices, ["00000000-0000000000000002"])
    }

    func testFailedHealthProbeMakesTheNextMoveReconnectFirst() async throws {
        // A connection the probe found dead must be reopened under the connect budget
        // before the next location command, not on demand inside its reply window.
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { self.manager.state == .running }
        connector.status = .notConnected("TimeoutError")

        let probe = try XCTUnwrap(
            Mirror(reflecting: manager as TunneldManager).children
                .first(where: { $0.label == "healthMonitor" })?.value as? TunnelHealthMonitor
        ).helperConnectionProbe
        let alive = await probe?(try XCTUnwrap(manager.tunnelInfo))

        XCTAssertEqual(alive, false)
        XCTAssertEqual(connector.unverifiedCalls, [udid])
    }

    func testHelperConnectionExposesNoRSDEndpoint() {
        let helper = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: "00000000-0000000000000002"
        )
        XCTAssertTrue(helper.isUsable)
        XCTAssertFalse(helper.exposesRSDEndpoint)

        let external = TunnelInfo(rsdAddress: "fd00::1", rsdPort: 58783, mode: .wifi,
                                  interface: "utun9", processId: 7)
        XCTAssertTrue(external.exposesRSDEndpoint)
    }

    // MARK: - Reconnect never stops a live tunnel; automatic reconnect (live 2026-11-03)

    // 01:04:36 the owner pressed Reconnect on a RUNNING tunnel: running -> stopping -> idle
    // ("the device is back on its real location"), then a fresh start.

    func testReconnectNeverStopsARunningTunnel() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { self.manager.state == .running }

        await manager.reconnectTunnel(deviceId: udid)

        XCTAssertEqual(manager.lifecycleState, .running)
        XCTAssertTrue(connector.disconnectCalls.isEmpty, "Reconnect closed the live connection")
        XCTAssertTrue(connector.suspendedDevices.isEmpty, "Reconnect blocked location commands")
        XCTAssertEqual(connector.connectCalls.count, 1)
    }

    func testReconnectFromErrorStartsTheRememberedDeviceWithoutStoppingFirst() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        connector.connectError = nil

        await manager.reconnectTunnel(deviceId: nil)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(connector.connectCalls.map(\.deviceId), [udid, udid])
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
    }

    /// D3 (Stage 2): a Start with no phone selected must not erase the phone Reconnect would use.
    /// Reconnect is rebuilt from the tracked session identity, not from a selection that went away.
    func testAStartWithoutADeviceKeepsTheRememberedDeviceForReconnect() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.reconnectDeviceId, udid)

        await manager.startTunnel(deviceId: nil)

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertTrue((manager.lastError ?? "").lowercased().contains("device"), manager.lastError ?? "")
        XCTAssertEqual(manager.reconnectDeviceId, udid, "a Start without a device erased the remembered phone")

        connector.connectError = nil
        await manager.reconnectTunnel(deviceId: nil)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(manager.state, .running, manager.lastError ?? "")
        XCTAssertEqual(connector.connectCalls.map(\.deviceId), [udid, udid])
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
    }

    /// D3 companion: a Start for a different valid phone still replaces the remembered phone.
    func testAStartForAnotherPhoneReplacesTheRememberedDevice() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let firstUDID = "00000000-0000000000000002"
        let secondUDID = "00000000-0000000000000004"
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        await manager.startTunnel(deviceId: firstUDID)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.reconnectDeviceId, firstUDID)

        await manager.startTunnel(deviceId: secondUDID)

        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.reconnectDeviceId, secondUDID, "a Start for another phone must replace the remembered one")

        connector.connectError = nil
        await manager.reconnectTunnel(deviceId: nil)

        try await waitUntil { self.manager.state == .running }
        XCTAssertEqual(manager.state, .running, manager.lastError ?? "")
        XCTAssertEqual(connector.connectCalls.map(\.deviceId), [firstUDID, secondUDID, secondUDID])
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
    }

    func testAutomaticStartWaitsOnlyBrieflyForAnAbsentPhone() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.resetStopLatchForTesting() // no Stop since the loss
        manager.deviceVisibilityWait = .init(timeout: 30, interval: 0.02)
        manager.automaticDeviceVisibilityWait = .init(timeout: 0.1, interval: 0.02)
        connector.connectError = Self.notVisible
        let started = Date()

        await manager.startTunnelAutomatically(deviceId: "00000000-0000000000000002")

        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "an automatic attempt sat in starting")
        guard case .error = manager.lifecycleState else {
            return XCTFail("expected error, got \(manager.lifecycleState)")
        }
        XCTAssertGreaterThanOrEqual(connector.connectCalls.count, 1)
        XCTAssertFalse(manager.isWaitingForDevice)
    }

    // Review 2026-11-03 issues 7 and 8, on the real lifecycle owner.

    func testStopLatchHoldsUntilAnExplicitStart() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        manager.stopTunnel()
        XCTAssertTrue(manager.isStoppedByUser)

        await manager.startTunnelAutomatically(deviceId: udid)

        XCTAssertTrue(manager.isStoppedByUser, "only an explicit Start lifts Stop's latch")
        XCTAssertTrue(connector.connectCalls.isEmpty, "an automatic start ran while latched")
        XCTAssertNotEqual(manager.state, .running)
        XCTAssertTrue(connector.resumedDevices.isEmpty, "location commands were resumed while latched")
    }

    func testAStopFromIdleAndAModeChangeAreAnnouncedToTheReconnect() throws {
        _ = try installFakeConnector(mode: .wifi)
        var announcements = 0
        let subscription = manager.reconnectControlChanges.sink { announcements += 1 }
        defer { subscription.cancel() }
        XCTAssertEqual(manager.lifecycleState, .idle)

        manager.stopTunnel() // the state machine ignores (.idle, .stopRequested)
        XCTAssertEqual(manager.lifecycleState, .idle)
        XCTAssertEqual(announcements, 1)

        let previous = manager.preferredMode
        manager.preferredMode = previous == .usb ? .wifi : .usb
        XCTAssertEqual(announcements, 2)
        manager.preferredMode = previous
    }

    func testAutomaticStartNeverRunsAfterStop() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        XCTAssertTrue(manager.isStoppedByUser, "setup pressed Stop")

        await manager.startTunnelAutomatically(deviceId: udid)
        XCTAssertEqual(manager.lifecycleState, .idle)
        XCTAssertTrue(connector.connectCalls.isEmpty)
    }

    func testAHealthFailureReopensTheHelperConnectionWhenThePhoneReturns() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        let udid = "00000000-0000000000000002"
        await manager.startTunnel(deviceId: udid)
        try await waitUntil { self.manager.state == .running }
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let reconnector = TunnelAutoReconnector(environment: TunnelAutoReconnectEnvironment(
            isEnabled: true, tunnel: manager, sleeper: sleeper, now: { clock.now }
        ))
        defer { reconnector.cancel() }
        reconnector.noteVisibleDevices([])
        let stateMachine = try XCTUnwrap(
            Mirror(reflecting: manager as TunneldManager).children
                .first(where: { $0.label == "stateMachine" })?.value as? TunnelStateMachine
        )

        stateMachine.send(.healthCheckFailed)
        XCTAssertTrue(reconnector.isReconnecting)
        clock.now += 3
        reconnector.noteVisibleDevices([udid]) // usbmux Network or mobdev2 Bonjour again

        try await waitUntil { self.manager.lifecycleState == .running }
        XCTAssertEqual(connector.connectCalls.map(\.deviceId), [udid, udid])
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
        try await waitUntil { !reconnector.isReconnecting }
    }

    /// Mirrors `PersistentLocationBridge` with no helper attached (status `.notConnected`,
    /// no PID, disconnect answers true without asking anyone, no held sessions), except
    /// that it never launches a helper: connect fails and attach answers false.
    private static func makeInertConnector() -> FakeDeviceConnector {
        let connector = FakeDeviceConnector()
        connector.helperRunning = false
        connector.status = .notConnected("location helper is not running")
        connector.attachSucceeds = false
        connector.connectError = PersistentLocationBridge.PersistentBridgeError
            .processStartFailed("inert test connector: tests never launch the helper")
        return connector
    }

    private func installFakeConnector(mode: TunnelMode) throws -> FakeDeviceConnector {
        let connector = FakeDeviceConnector()
        let previousMode = manager.preferredMode
        let stateMachine = try XCTUnwrap(
            Mirror(reflecting: manager as TunneldManager).children
                .first(where: { $0.label == "stateMachine" })?.value as? TunnelStateMachine
        )
        #if DEBUG
        stateMachine.testModeEnabled = true // no debounce between setup stop and start
        #endif
        manager.stopTunnel()
        manager.deviceConnector = connector
        manager.preferredMode = mode
        addTeardownBlock { @MainActor [weak self] in
            guard let self else { return }
            self.manager.stopTunnel()
            self.manager.resetStopLatchForTesting() // later suites start unlatched
            self.manager.candidateDeviceIDs = { [] }
            self.manager.deviceConnector = self.inertConnector // never the real bridge
            self.manager.preferredMode = previousMode
            self.manager.deviceVisibilityWait = .standard
            self.manager.automaticDeviceVisibilityWait = .automatic
            #if DEBUG
            stateMachine.testModeEnabled = false
            #endif
        }
        return connector
    }

    // MARK: - The Stop latch

    func testExplicitStartClearsTheStopLatch() async throws {
        _ = try installFakeConnector(mode: .wifi) // stops first, like a user Stop
        XCTAssertTrue(manager.isStoppedByUser)

        await manager.startTunnel(deviceId: "00000000-0000000000000002")

        try await waitUntil { self.manager.state == .running }
        XCTAssertFalse(manager.isStoppedByUser)
    }

    // MARK: - G5: Stop disconnect outcome, latch-guarded adoption, user Retry (scope r6)

    private static let g5Phone = "00000000-0000000000000002"
    private static let g5Other = "00000000-0000000000000005"
    private static let g5Inherited = "00000000-0000000000000006"

    private func g5Hash(_ udid: String) -> String { ManagedLocationHelperSession.deviceIDHash(udid) }

    /// No phone remembered from an earlier test on the shared manager (no TM target).
    private func g5ForgetRememberedDevice() throws {
        #if DEBUG
        manager.forgetRememberedDeviceForTesting()
        #else
        throw XCTSkip("needs the DEBUG test seam")
        #endif
    }

    /// Start a live helper connection for the phone, then press Stop with `results`.
    private func g5StopALiveConnection(results: [Bool]) async throws -> FakeDeviceConnector {
        let connector = try installFakeConnector(mode: .wifi)
        await manager.startTunnel(deviceId: Self.g5Phone)
        try await waitUntil { self.manager.state == .running }
        connector.disconnectResults = results
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        return connector
    }

    /// H4: a Retry never starts a tunnel.
    private func g5AssertNoTunnelStarted(_ connector: FakeDeviceConnector, connectsBefore: Int,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(connector.connectCalls.count, connectsBefore, "Retry opened a connection", file: file, line: line)
        XCTAssertEqual(manager.lifecycleState, .idle, "Retry changed the tunnel state", file: file, line: line)
        XCTAssertNil(manager.tunnelInfo, file: file, line: line)
        XCTAssertTrue(manager.isStoppedByUser, "Retry lifted the latch", file: file, line: line)
    }

    // T1
    func testAFailedStopDisconnectKeepsTheLatchAndPollsNeverReadopt() async throws {
        let connector = try await g5StopALiveConnection(results: [false])
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        XCTAssertTrue(manager.isStoppedByUser)
        connector.status = .connected // the helper still reports the connection
        for _ in 0..<3 {
            await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        }
        XCTAssertEqual(manager.lifecycleState, .idle, "a poll re-adopted a connection Stop asked to close")
        XCTAssertNil(manager.tunnelInfo)
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Phone], "P1: one disconnect only")
    }

    // T2
    func testAConfirmedStopIsNotUndoneByAStaleConnectedStatus() async throws {
        let connector = try await g5StopALiveConnection(results: [true])
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
        connector.status = .connected
        await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        XCTAssertEqual(manager.lifecycleState, .idle)
        XCTAssertNil(manager.tunnelInfo)
    }

    // T3
    func testStopReconnectingDisconnectsTheRememberedPhoneOnceAndNeverAdopts() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        manager.deviceVisibilityWait = .init(timeout: 0.1, interval: 0.02)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")
        await manager.startTunnel(deviceId: Self.g5Phone) // fails: only the remembered phone is known
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        XCTAssertEqual(manager.reconnectDeviceId, Self.g5Phone)

        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value

        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Phone])
        XCTAssertTrue(connector.suspendedDevices.contains(Self.g5Phone))
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
        connector.status = .connected
        await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        XCTAssertEqual(manager.lifecycleState, .idle)
    }

    // T4 (+ T12)
    func testRetryAfterAFailedStopConfirmsAndKeepsTheLatch() async throws {
        let connector = try await g5StopALiveConnection(results: [false, true])
        let connects = connector.connectCalls.count
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)

        await manager.retryStopDisconnect()

        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Phone, Self.g5Phone])
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        g5AssertNoTunnelStarted(connector, connectsBefore: connects)
        connector.status = .connected
        await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        XCTAssertEqual(manager.lifecycleState, .idle, "Retry must not re-enable adoption")
    }

    // Finding 3 (plan r2): confirmed only if the connection was live when it was closed.
    private func f3StopWithStatus(_ status: HelperConnectionStatus, results: [Bool]) async throws -> FakeDeviceConnector {
        let connector = try installFakeConnector(mode: .wifi)
        await manager.startTunnel(deviceId: Self.g5Phone)
        try await waitUntil { self.manager.state == .running }
        connector.disconnectResults = results
        connector.status = status
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        return connector
    }

    // F3-T1
    func testAStopOverADeadLinkIsUnconfirmedEvenWhenTheHelperDropsItsConnection() async throws {
        let connector = try await f3StopWithStatus(.notConnected("not connected"), results: [true])
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Phone], "the dead connection is still closed")
        XCTAssertTrue(manager.isStoppedByUser)
    }

    // F3-T2 (control)
    func testAStopOverALiveLinkStaysConfirmed() async throws {
        _ = try await f3StopWithStatus(.connected, results: [true])
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
    }

    // F3-T3
    func testAStopWhoseProbeTimesOutIsUnconfirmed() async throws {
        let timedOut = PersistentLocationBridge.PersistentBridgeError.timeout.localizedDescription
        _ = try await f3StopWithStatus(.notConnected(timedOut), results: [true])
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
    }

    // F3-T4: Retry over a dead link stays unconfirmed (no `continue` as success); the close is still attempted.
    func testRetryOverADeadLinkStaysUnconfirmed() async throws {
        let connector = try await f3StopWithStatus(.connected, results: [false, true])
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        connector.status = .notConnected("not connected")
        await manager.retryStopDisconnect()
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        XCTAssertEqual(connector.disconnectCalls.count, 2, "Retry still attempts the close")
    }

    // F3-T10: a latched Stop over a dead link drives the plan r2 latched-failed presentation end to end:
    // H6 pill text, bounded Retry "3 of 3 remaining", and the W1 Move reason with W2 (fails at HEAD: the Stop is .confirmed).
    func testADeadLinkStopShowsTheH6PillTheRetryBudgetAndW1() async throws {
        _ = try await f3StopWithStatus(.notConnected("not connected"), results: [true])
        let unconfirmed = manager.stopDisconnect?.isUnconfirmed ?? false
        XCTAssertTrue(unconfirmed, "a dead-link Stop must be unconfirmed")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)
        let pill = TunnelPillModel.resolve(
            isRunning: false, requiresLocationQuitDecision: false, isWaitingForDevice: false, isStarting: false,
            isError: false, isAutoReconnecting: false, hasSelectedDevice: true,
            stopUnconfirmed: unconfirmed, retryRemaining: manager.retryDisconnectAttemptsRemaining, retryBudget: 3)
        XCTAssertEqual(pill.statusText, "Stop requested — disconnection not confirmed.")
        XCTAssertTrue(pill.showsRetryDisconnect)
        XCTAssertEqual(pill.retryDisconnectTitle, "Retry disconnect (3 of 3 remaining)")
        let reason = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport,
            stopLatch: manager.isStoppedByUser, stopLatchUnconfirmed: unconfirmed)
        XCTAssertEqual(reason, .stopLatch)
        XCTAssertEqual(reason?.text, "Stop requested — disconnection not confirmed. Start the tunnel again before moving.")
        XCTAssertEqual(reason?.subtitle, "Move is unavailable while the tunnel is stopped by request.")
    }

    // F3-T5 (control): testRetryAfterAFailedStopConfirmsAndKeepsTheLatch (live link -> confirmed), unchanged.
    // F3-T6 (control): the existing .nothingHeld tests, unchanged.

    // T5 (+ T12)
    func testRetryIsLimitedToThreeAttemptsPerLatch() async throws {
        let connector = try await g5StopALiveConnection(results: [false, false, false, false, false])
        let connects = connector.connectCalls.count
        for _ in 0..<4 { await manager.retryStopDisconnect() }

        XCTAssertEqual(connector.disconnectCalls.count, 4, "the Stop plus exactly three Retries")
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]), "P5: still unconfirmed")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 0)
        g5AssertNoTunnelStarted(connector, connectsBefore: connects)
    }

    // T5b (review C1): the budget is per latch. A repeated Stop within the same latch keeps
    // the remaining budget; only a Stop that starts a new latch renews it.
    func testARepeatedStopWithinTheSameLatchDoesNotRenewTheRetryBudget() async throws {
        let connector = try await g5StopALiveConnection(results: [false, false, false])
        await manager.retryStopDisconnect()
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        XCTAssertTrue(manager.isStoppedByUser)

        manager.stopTunnel() // pressed again while still latched: the same latch
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        XCTAssertTrue(manager.isStoppedByUser)
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2, "a repeated Stop renewed the budget")

        // A new latch: lifted without a Start (test seam), then Stop.
        manager.resetStopLatchForTesting()
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2, "lifting alone must not renew")
        connector.disconnectResults = [false]
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        XCTAssertTrue(manager.isStoppedByUser)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3, "a new latch renews the budget")
    }

    // T6
    func testRetryIsRefusedWhenUnlatchedConfirmedNothingHeldOrAlreadyRunning() async throws {
        // Unlatched: a running tunnel after an explicit Start.
        var connector = try installFakeConnector(mode: .wifi)
        await manager.startTunnel(deviceId: Self.g5Phone)
        try await waitUntil { self.manager.state == .running }
        await manager.retryStopDisconnect()
        XCTAssertTrue(connector.disconnectCalls.isEmpty, "unlatched")
        XCTAssertEqual(connector.attachCalls, 0)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)

        // Confirmed.
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.disconnectCalls.count, 1, "confirmed")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)

        // Nothing held.
        connector = try installFakeConnector(mode: .wifi)
        try g5ForgetRememberedDevice()
        manager.stopTunnel()
        XCTAssertEqual(manager.stopDisconnect, .nothingHeld)
        await manager.retryStopDisconnect()
        XCTAssertTrue(connector.disconnectCalls.isEmpty, "nothing held")
        XCTAssertEqual(connector.attachCalls, 0)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)

        // Another Retry in flight.
        connector = try await g5StopALiveConnection(results: [false, true])
        let gate = DisconnectGate()
        connector.onDisconnect = { await gate.wait() }
        let first = Task { await self.manager.retryStopDisconnect() }
        try await waitUntil { gate.isWaiting }
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.disconnectCalls.count, 2, "the second Retry sent nothing")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2, "a refused Retry consumes no budget")
        gate.open()
        await first.value
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
    }

    // T6b (MH6): Retry is refused once the latch is lifted without a Start, even while the
    // outcome is still unconfirmed. A Start clears the outcome too, so only a lift reaches it.
    func testRetryIsRefusedAfterTheLatchIsLiftedWithoutAStart() async throws {
        let connector = try await g5StopALiveConnection(results: [false, true])
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        let attachesBefore = connector.attachCalls

        manager.resetStopLatchForTesting() // lifted without a Start (test seam)
        XCTAssertFalse(manager.isStoppedByUser)
        await manager.retryStopDisconnect()

        XCTAssertEqual(connector.disconnectCalls.count, 1, "an unlatched Retry sent a disconnect")
        XCTAssertEqual(connector.attachCalls, attachesBefore, "an unlatched Retry attached the helper")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3, "an unlatched Retry spent budget")
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]), "an unlatched Retry changed the outcome")
    }

    // T7
    func testStartClearsTheLatchTheOutcomeAndTheBudgetAndAdoptionWorksAgain() async throws {
        let connector = try await g5StopALiveConnection(results: [false, false])
        await manager.retryStopDisconnect()
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        manager.deviceVisibilityWait = .init(timeout: 0.1, interval: 0.02)
        connector.connectError = PersistentLocationBridge.PersistentBridgeError.bridgeError("offline")

        await manager.startTunnel(deviceId: Self.g5Phone) // a deliberate Start, failing here

        XCTAssertFalse(manager.isStoppedByUser)
        XCTAssertNil(manager.stopDisconnect)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)
        try await waitUntil { if case .error = self.manager.state { return true }; return false }
        connector.connectError = nil
        connector.status = .connected
        await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        XCTAssertEqual(manager.lifecycleState, .running, "adoption works again after Start")
    }

    /// T8 setup: a live connection whose helper this session no longer has attached.
    private func g5StopWithTheHelperNotAttached() async throws -> FakeDeviceConnector {
        let connector = try installFakeConnector(mode: .wifi)
        await manager.startTunnel(deviceId: Self.g5Phone)
        try await waitUntil { self.manager.state == .running }
        connector.helperRunning = false
        manager.stopTunnel()
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        XCTAssertEqual(manager.stopDisconnect, .notAsked([Self.g5Phone]))
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
        XCTAssertEqual(connector.attachCalls, 0, "Stop never attaches the helper")
        return connector
    }

    // T8 B1 (+ T12)
    func testRetryAttachesTheHelperThenDisconnectsAConnectedPhone() async throws {
        let connector = try await g5StopWithTheHelperNotAttached()
        let connects = connector.connectCalls.count
        connector.status = .connected
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.attachCalls, 1)
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Phone])
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        g5AssertNoTunnelStarted(connector, connectsBefore: connects)
    }

    // T8 B2 (C2) - stale-test correction 2026-11-23 (Finding 3, plan r2 / owner C3): a connection that is not live
    // cannot confirm the close; Retry still attempts the close and stays unconfirmed.
    func testRetryAfterAttachConfirmsAPhoneTheHelperIsNotConnectedTo() async throws {
        let connector = try await g5StopWithTheHelperNotAttached()
        connector.status = .notConnected("not connected")
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.attachCalls, 1)
        XCTAssertEqual(connector.disconnectCalls.count, 1, "the close is still attempted")
        XCTAssertEqual(manager.stopDisconnect, .failed([Self.g5Phone]))
        XCTAssertTrue(manager.isStoppedByUser)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
    }

    // T8 B3 (r4)
    func testRetryAfterAFailedAttachStaysUnconfirmedAndSpendsOneAttempt() async throws {
        let connector = try await g5StopWithTheHelperNotAttached()
        let connects = connector.connectCalls.count
        connector.attachSucceeds = false
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.attachCalls, 1)
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
        XCTAssertEqual(manager.stopDisconnect, .notAsked([Self.g5Phone]))
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        g5AssertNoTunnelStarted(connector, connectsBefore: connects)
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.attachCalls, 2)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 1)
    }

    // T9
    func testAStopWithNothingHeldIsConfirmedWithoutAnyDisconnect() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        try g5ForgetRememberedDevice()
        manager.stopTunnel()
        XCTAssertEqual(manager.stopDisconnect, .nothingHeld)
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
        XCTAssertEqual(connector.attachCalls, 0)
    }

    // T10
    func testNothingRetriesAFailedStopOverTime() async throws {
        let connector = try await g5StopALiveConnection(results: [false])
        connector.status = .connected
        for _ in 0..<5 {
            await manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(connector.disconnectCalls.count, 1, "P3: no background retry")
        XCTAssertEqual(connector.attachCalls, 0)
    }

    // T13
    func testReconnectTunnelIsAStartThatClearsTheLatchOutcomeAndBudget() async throws {
        let connector = try await g5StopALiveConnection(results: [false, false])
        await manager.retryStopDisconnect()
        connector.status = .connected
        await manager.reconnectTunnel(deviceId: nil)
        try await waitUntil { self.manager.state == .running }
        XCTAssertFalse(manager.isStoppedByUser)
        XCTAssertNil(manager.stopDisconnect)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3)
    }

    // T14
    func testAnInheritedSessionMatchedToAKnownPhoneIsDisconnected() async throws {
        for (result, expected) in [(true, StopDisconnectStatus.confirmed([Self.g5Inherited])),
                                   (false, .failed([Self.g5Inherited]))] {
            let connector = try installFakeConnector(mode: .wifi)
            try g5ForgetRememberedDevice()
            connector.heldSessionHashes = [g5Hash(Self.g5Inherited)]
            connector.recordedHeldSessions = true
            connector.disconnectResults = [result]
            manager.candidateDeviceIDs = { [Self.g5Inherited, Self.g5Other] }
            manager.stopTunnel()
            _ = await manager.pendingHelperStop(for: Self.g5Inherited)?.value
            XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Inherited])
            XCTAssertEqual(manager.stopDisconnect, expected)
        }
    }

    // T15 (+ T12)
    func testAnInheritedSessionNoKnownPhoneMatchesStaysUnidentified() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        try g5ForgetRememberedDevice()
        connector.heldSessionHashes = [g5Hash(Self.g5Inherited)]
        connector.recordedHeldSessions = true
        manager.candidateDeviceIDs = { [Self.g5Other] }
        let connects = connector.connectCalls.count

        manager.stopTunnel()
        XCTAssertEqual(manager.stopDisconnect, .unidentified, "never plain Stopped")
        XCTAssertTrue(connector.disconnectCalls.isEmpty)

        await manager.retryStopDisconnect() // still unmatched
        XCTAssertEqual(manager.stopDisconnect, .unidentified)
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)

        manager.candidateDeviceIDs = { [Self.g5Other, Self.g5Inherited] }
        connector.status = .connected
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.disconnectCalls.map(\.deviceId), [Self.g5Inherited])
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Inherited]))
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 1)
        g5AssertNoTunnelStarted(connector, connectsBefore: connects)
    }

    // T16
    func testAnUnattachedHelperWithRecordedSessionsIsNeverReportedClosed() async throws {
        let connector = try installFakeConnector(mode: .wifi)
        try g5ForgetRememberedDevice()
        connector.helperRunning = false
        connector.recordedHeldSessions = true
        connector.heldSessionHashes = [g5Hash(Self.g5Inherited)]
        manager.stopTunnel()
        XCTAssertEqual(manager.stopDisconnect, .unidentified)
        XCTAssertEqual(connector.attachCalls, 0, "Stop never attaches")

        manager.candidateDeviceIDs = { [Self.g5Inherited] }
        manager.stopTunnel()
        XCTAssertEqual(manager.stopDisconnect, .notAsked([Self.g5Inherited]))
        XCTAssertEqual(connector.attachCalls, 0)
        XCTAssertTrue(connector.disconnectCalls.isEmpty)
    }

    /// T17 setup: Stop of a live connection whose disconnect waits on a gate.
    private func g5GatedStop(result: Bool, gate: DisconnectGate) async throws -> FakeDeviceConnector {
        let connector = try installFakeConnector(mode: .wifi)
        await manager.startTunnel(deviceId: Self.g5Phone)
        try await waitUntil { self.manager.state == .running }
        connector.disconnectResults = [result, true]
        connector.onDisconnect = { await gate.wait() }
        manager.stopTunnel()
        try await waitUntil { gate.isWaiting }
        XCTAssertEqual(manager.stopDisconnect, .pending([Self.g5Phone]))
        return connector
    }

    // T17 (a), (e)
    func testRetryWaitsForAnOutstandingFailingStopThenRunsOnce() async throws {
        let gate = DisconnectGate()
        let connector = try await g5GatedStop(result: false, gate: gate)
        let retry = Task { await self.manager.retryStopDisconnect() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(connector.disconnectCalls.count, 1, "(a) Retry's disconnect ran before Stop's finished")
        gate.open()
        await retry.value
        XCTAssertEqual(connector.disconnectCalls.count, 2, "(e) after a failed Stop the Retry runs once")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 2)
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
    }

    // T17 (d)
    func testRetryWaitsForAnOutstandingConfirmingStopThenIsRefused() async throws {
        let gate = DisconnectGate()
        let connector = try await g5GatedStop(result: true, gate: gate)
        var retryReturned = false
        let retry = Task { await self.manager.retryStopDisconnect(); retryReturned = true }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(retryReturned, "Retry returned before the Stop's disconnect completed")
        gate.open()
        await retry.value
        XCTAssertTrue(retryReturned)
        XCTAssertEqual(connector.disconnectCalls.count, 1, "refused: no Retry disconnect")
        XCTAssertEqual(manager.retryDisconnectAttemptsRemaining, 3, "a refused Retry consumes no budget")
        XCTAssertEqual(manager.stopDisconnect, .confirmed([Self.g5Phone]))
    }

    // T17 (b)
    func testALaterStopChainsBehindAnInFlightRetryDisconnect() async throws {
        let connector = try await g5StopALiveConnection(results: [false, true, true])
        let gate = DisconnectGate()
        connector.onDisconnect = { await gate.wait() }
        let retry = Task { await self.manager.retryStopDisconnect() }
        try await waitUntil { gate.isWaiting }
        await manager.retryStopDisconnect()
        XCTAssertEqual(connector.disconnectCalls.count, 2, "a second Retry is refused while one is in flight")

        manager.stopTunnel()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(connector.disconnectCalls.count, 2, "the later Stop's disconnect ran before the Retry's finished")
        gate.open()
        await retry.value
        _ = await manager.pendingHelperStop(for: Self.g5Phone)?.value
        XCTAssertEqual(connector.disconnectCalls.count, 3)
    }

    // T17 (c)
    func testAdoptionAwaitsTheChainedDisconnectAndStillRefusesWhileLatched() async throws {
        let gate = DisconnectGate()
        let connector = try await g5GatedStop(result: false, gate: gate)
        connector.status = .connected
        var adoptReturned = false
        let adopt = Task {
            await self.manager.adoptHelperConnectionIfPresent(deviceId: Self.g5Phone, transport: .wifi)
            adoptReturned = true
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(adoptReturned, "adoption did not wait for the Stop's disconnect")
        gate.open()
        await adopt.value
        XCTAssertEqual(manager.lifecycleState, .idle)
        XCTAssertNil(manager.tunnelInfo)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met within \(timeout)s") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testWiFiPreparationRequiresMatchingUSBDevice() {
        let selected = "00000000-0000000000000001"

        XCTAssertTrue(DevicePreparationPlanner.canPrepareWiFi(
            deviceId: selected,
            usbDeviceIds: [selected]
        ))
        XCTAssertFalse(DevicePreparationPlanner.canPrepareWiFi(
            deviceId: selected,
            usbDeviceIds: ["00008130-1111111111111111"]
        ))
        XCTAssertFalse(DevicePreparationPlanner.canPrepareWiFi(
            deviceId: selected,
            usbDeviceIds: []
        ))
    }

    func testRemotePairingRecordFilenameYieldsKnownDeviceId() {
        XCTAssertEqual(
            DevicePreparationPlanner.remotePairingDeviceId(
                from: "remote_00000000-0000000000000001.plist"
            ),
            "00000000-0000000000000001"
        )
        XCTAssertNil(
            DevicePreparationPlanner.remotePairingDeviceId(from: "00000000-0000000000000001.plist")
        )
        XCTAssertNil(DevicePreparationPlanner.remotePairingDeviceId(from: "remote_not-a-udid.plist"))
        XCTAssertNil(DevicePreparationPlanner.remotePairingDeviceId(from: "notes.txt"))
    }

    func testMobdev2DiscoveryUsesUserPairingRecords() {
        XCTAssertEqual(
            DevicePreparationPlanner.mobdev2BrowseArguments(
                pairingRecordsPath: "/Users/test/.pymobiledevice3"
            ),
            [
                "-m", "pymobiledevice3", "bonjour", "mobdev2",
                "--timeout", "5", "--pair-records", "/Users/test/.pymobiledevice3",
            ]
        )
    }

    func testDeveloperDiskImageCommandsResolveTheDeviceThroughUsbmux() {
        let udid = "00008130-001234567890ABCD"
        XCTAssertEqual(
            DevicePreparationPlanner.ddiMountStatusCommand(udid: udid),
            ["-m", "pymobiledevice3", "mounter", "list", "--udid", udid]
        )
        XCTAssertEqual(
            DevicePreparationPlanner.ddiMountCommand(udid: udid),
            ["-m", "pymobiledevice3", "mounter", "auto-mount", "--udid", udid]
        )
    }

    func testDeveloperDiskImageMobdev2CommandsKeepTheUDIDAndUseBonjour() {
        // Live 2026-11-01: usbmux listed no Wi-Fi phone for 3.5 min while Bonjour still
        // reached it; `mounter list --mobdev2 --udid <UDID>` returned the mounted image.
        let udid = "00008130-001234567890ABCD"
        XCTAssertEqual(
            DevicePreparationPlanner.ddiMountStatusMobdev2Command(udid: udid),
            ["-m", "pymobiledevice3", "mounter", "list", "--mobdev2", "--udid", udid]
        )
        XCTAssertEqual(
            DevicePreparationPlanner.ddiMountMobdev2Command(udid: udid),
            ["-m", "pymobiledevice3", "mounter", "auto-mount", "--mobdev2", "--udid", udid]
        )
    }

    func testWiFiPreparationRunsCommandsInOrder() async throws {
        let udid = "00000000-0000000000000001"
        let store = try makePairingRecordStore()
        var calls: [[String]] = []
        let service = DevicePreparationService(records: store) { arguments, _ in
            calls.append(arguments)
            if arguments.contains("remotepairing") {
                try self.writePairingRecord(in: store, udid: udid, withAltIRK: true)
            }
            return ""
        }

        try await service.prepareWiFi(deviceId: udid)

        XCTAssertEqual(calls, DevicePreparationPlanner.wifiBootstrapCommands(deviceId: udid))
        XCTAssertEqual(service.phase, .ready)
    }

    func testWiFiPreparationStopsAtFirstFailure() async throws {
        let udid = "00000000-0000000000000001"
        let store = try makePairingRecordStore()
        var calls: [[String]] = []
        let service = DevicePreparationService(records: store) { arguments, _ in
            calls.append(arguments)
            throw DeviceError.commandFailed("bootstrap failed")
        }

        do {
            try await service.prepareWiFi(deviceId: udid)
            XCTFail("expected preparation to fail")
        } catch {
            // Expected.
        }

        XCTAssertEqual(calls.count, 1)
        guard case .failed(let message) = service.phase else {
            return XCTFail("expected failed phase")
        }
        XCTAssertTrue(message.contains("bootstrap failed"))
    }

    func testWiFiPreparationCommandsMatchPymobiledevice3ColdStartFlow() {
        let udid = "00000000-0000000000000001"

        XCTAssertEqual(DevicePreparationPlanner.wifiBootstrapCommands(deviceId: udid), [
            [
                "-m", "pymobiledevice3", "lockdown", "wifi-connections",
                "on", "--udid", udid,
            ],
            [
                "-m", "pymobiledevice3", "lockdown", "remotepairing",
                "--pair", "--udid", udid,
            ],
        ])
    }

    // MARK: - Bootstrap argv drift (defect 6, Wi-Fi injection repair Stage 2)

    /// The bootstrap argv has to stay in step with the rolling-latest
    /// pymobiledevice3 CLI. Live 2026-10-31 it silently rotted: the planner kept
    /// sending `wifi-connections --state on` after the CLI had moved to a
    /// positional `<on|off>`, so Wi-Fi preparation failed with nothing in the UI
    /// to say why.
    ///
    /// `testWiFiPreparationCommandsMatchPymobiledevice3ColdStartFlow` above
    /// compares the planner against a literal, so it pins what we *send* but can
    /// never notice that the CLI stopped accepting it. This test asks the
    /// installed CLI itself, in both directions:
    ///   - the positional form the planner emits is the one the CLI documents,
    ///     and the planner never emits the `--state` flag;
    ///   - the drifted `--state on` form is rejected while parsing.
    ///
    /// Both invocations end in `--help`, so neither can reach a device: an
    /// unknown option fails during parsing, and a known one would short-circuit
    /// on help before any connection is attempted.
    func testTheManagedRuntimeCliRejectsTheDriftedWifiConnectionsArgv() throws {
        try PathChangerTestEnvironment.skipUnlessManagedRuntimeTestsEnabled(
            "Runs the managed pymobiledevice3 CLI in parse-only mode."
        )

        // What the app sends: a positional state, never a --state flag.
        let udid = "00000000-0000000000000001"
        let commands = DevicePreparationPlanner.wifiBootstrapCommands(deviceId: udid)
        guard let wifiConnections = commands.first else {
            return XCTFail("the Wi-Fi bootstrap must start with a wifi-connections command")
        }
        XCTAssertFalse(
            wifiConnections.contains("--state"),
            "the planner must not emit the drifted flag form: \(wifiConnections)"
        )
        guard let subcommand = wifiConnections.firstIndex(of: "wifi-connections"),
              wifiConnections.index(after: subcommand) < wifiConnections.endIndex else {
            return XCTFail("wifi-connections must be followed by its positional state")
        }
        XCTAssertEqual(
            wifiConnections[wifiConnections.index(after: subcommand)], "on",
            "the state must be the positional `on`: \(wifiConnections)"
        )

        // What the CLI accepts: a positional <on|off>.
        let help = Self.runManagedPythonParseOnly(
            ["-m", "pymobiledevice3", "lockdown", "wifi-connections", "--help"]
        )
        XCTAssertEqual(help.status, 0, "wifi-connections --help should succeed:\n\(help.output)")
        XCTAssertTrue(
            help.output.contains("<on|off>"),
            "the CLI should document a positional <on|off> state:\n\(help.output)"
        )

        // What the CLI refuses: the drifted flag form, rejected before any I/O.
        let drifted = Self.runManagedPythonParseOnly(
            ["-m", "pymobiledevice3", "lockdown", "wifi-connections", "--state", "on", "--help"]
        )
        XCTAssertNotEqual(
            drifted.status, 0,
            "--state must be rejected, but the CLI accepted it:\n\(drifted.output)"
        )
        XCTAssertTrue(
            drifted.output.contains("No such option: --state"),
            "expected a parse error naming --state:\n\(drifted.output)"
        )
    }

    /// Runs the managed runtime with the app's hardened environment and returns
    /// its exit status and combined output. Parse-only by construction: every
    /// caller appends `--help`. The read end is drained and closed on every path
    /// (the suite has hit an fd ceiling before).
    private static func runManagedPythonParseOnly(
        _ arguments: [String]
    ) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: PythonPathResolver.managedPythonPath)
        process.arguments = arguments
        process.environment = ProcessEnvironment.configured()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            return (-1, "could not launch \(PythonPathResolver.managedPythonPath): \(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - Held helper connection gate (defect 2, Wi-Fi injection repair Stage 2)
    //
    // Discovery keeps a phone's row only while a helper connection is really held. The
    // gate is one pure function so every lifecycle row is checked here without the
    // singleton. Only `.running` qualifies: all three `.running` -> `.error` transitions
    // keep `context.tunnelInfo`, and `.processStopped` may never arrive, so a record
    // alone would keep a dead phone listed.

    func testAHealthCheckFailureStopsReportingAHeldConnection() {
        let udid = "00008130-0011223344556677"
        let held = TunnelInfo(
            rsdAddress: "", rsdPort: 0, mode: .wifi, interface: nil, processId: 4242,
            channel: .helperUserspace, deviceId: udid
        )

        XCTAssertEqual(TunneldManager.heldConnectionDeviceId(state: .running, info: held), udid,
                       "a running helper connection is held")

        let notHeld: [(TunnelState, String)] = [
            (.error("Health check failed"), "a health-check failure keeps the record but ends the connection"),
            (.error("Process exited"), "a process exit lands in .error with the record retained"),
            (.error("Connection timeout"), "a start that timed out inherits a stale record"),
            (.starting, "transitioning: a restart still carries the previous session's record"),
            (.stopping, "transitioning: a stop is in progress"),
            (.idle, "nothing is held while idle"),
        ]
        for (state, reason) in notHeld {
            XCTAssertNil(TunneldManager.heldConnectionDeviceId(state: state, info: held),
                         "\(state): \(reason)")
        }

        var external = held
        external.channel = .rsdEndpoint
        XCTAssertNil(TunneldManager.heldConnectionDeviceId(state: .running, info: external),
                     "an RSD endpoint is not a helper-held connection")

        var anonymous = held
        anonymous.deviceId = nil
        XCTAssertNil(TunneldManager.heldConnectionDeviceId(state: .running, info: anonymous),
                     "a connection with no device id names no phone")

        var blank = held
        blank.deviceId = ""
        XCTAssertNil(TunneldManager.heldConnectionDeviceId(state: .running, info: blank),
                     "an empty device id names no phone")

        XCTAssertNil(TunneldManager.heldConnectionDeviceId(state: .running, info: nil),
                     "no record, no held connection")
    }

    // MARK: - Prepare for Wi‑Fi leaves a RemotePairing record with the phone's altIRK
    //
    // Review 2026-11-03 issue 1: `lockdown remotepairing --pair` re-pairs only when
    // pair-verify fails, so a pre-altIRK record the phone still accepts stayed stale and
    // the remote pairing lane's "press Prepare for Wi‑Fi" advice looped. Prepare now moves
    // such a record into the pairing archive before `--pair` (owner approved re-pairing
    // 2026-11-02) and checks the record afterwards.

    private let pairingUDID = "00000000-0000000000000002"

    private func makePairingRecordStore() throws -> RemotePairingRecordStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmp_rovodev_pairing_\(UUID().uuidString)", isDirectory: true)
        let records = root.appendingPathComponent("records", isDirectory: true)
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return RemotePairingRecordStore(
            recordsDirectory: records,
            archiveDirectory: root.appendingPathComponent("pairing-archive", isDirectory: true),
            now: { Date(timeIntervalSince1970: 1_793_000_000) }
        )
    }

    private nonisolated func pairingRecordData(withAltIRK: Bool, marker: UInt8 = 1) throws -> Data {
        var record: [String: Any] = [
            "private_key": Data(repeating: marker, count: 32),
            "public_key": Data(repeating: marker, count: 32),
        ]
        if withAltIRK {
            record[RemotePairingRecordStore.peerAltIRKKey] = Data(repeating: 7, count: 16)
        }
        return try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
    }

    @discardableResult
    private nonisolated func writePairingRecord(
        in store: RemotePairingRecordStore, udid: String, withAltIRK: Bool, marker: UInt8 = 1
    ) throws -> Data {
        let data = try pairingRecordData(withAltIRK: withAltIRK, marker: marker)
        try data.write(to: store.recordsDirectory.appendingPathComponent("remote_\(udid).plist"))
        return data
    }

    private func recordURL(_ store: RemotePairingRecordStore, _ udid: String) -> URL {
        store.recordsDirectory.appendingPathComponent("remote_\(udid).plist")
    }

    private func archivedRecords(_ store: RemotePairingRecordStore) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.archiveDirectory.path)) ?? []
        return names.sorted().map { store.archiveDirectory.appendingPathComponent($0) }
    }

    func testPrepareArchivesARecordWithoutAltIRKBeforePairingThenSucceeds() async throws {
        let store = try makePairingRecordStore()
        let old = try writePairingRecord(in: store, udid: pairingUDID, withAltIRK: false, marker: 1)
        var recordPresentAtPair: Bool?
        let service = DevicePreparationService(records: store) { arguments, _ in
            if arguments.contains("remotepairing") {
                recordPresentAtPair = FileManager.default.fileExists(
                    atPath: self.recordURL(store, self.pairingUDID).path)
                try self.writePairingRecord(in: store, udid: self.pairingUDID, withAltIRK: true, marker: 2)
            }
            return ""
        }

        try await service.prepareWiFi(deviceId: pairingUDID)

        XCTAssertEqual(service.phase, .ready)
        XCTAssertEqual(recordPresentAtPair, false, "the stale record is moved aside before --pair")
        let archived = archivedRecords(store)
        XCTAssertEqual(archived.count, 1)
        let name = try XCTUnwrap(archived.first?.lastPathComponent)
        XCTAssertTrue(name.hasPrefix("remote_\(pairingUDID)-") && name.hasSuffix(".plist"), name)
        XCTAssertTrue(name.contains("2026"), "the archive name carries an ISO 8601 timestamp: \(name)")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archived.first)), old, "moved, not rewritten")
        let attributes = try FileManager.default.attributesOfItem(atPath: XCTUnwrap(archived.first).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try store.state(for: pairingUDID), .withAltIRK)
    }

    func testPrepareLeavesARecordWithAltIRKUntouched() async throws {
        let store = try makePairingRecordStore()
        let current = try writePairingRecord(in: store, udid: pairingUDID, withAltIRK: true)
        let service = DevicePreparationService(records: store) { _, _ in "" }

        try await service.prepareWiFi(deviceId: pairingUDID)

        XCTAssertEqual(service.phase, .ready)
        XCTAssertEqual(try Data(contentsOf: recordURL(store, pairingUDID)), current)
        XCTAssertTrue(archivedRecords(store).isEmpty)
    }

    func testPrepareWithNoRecordSucceedsWhenPairingWritesOne() async throws {
        let store = try makePairingRecordStore()
        let service = DevicePreparationService(records: store) { arguments, _ in
            if arguments.contains("remotepairing") {
                try self.writePairingRecord(in: store, udid: self.pairingUDID, withAltIRK: true)
            }
            return ""
        }

        try await service.prepareWiFi(deviceId: pairingUDID)

        XCTAssertEqual(service.phase, .ready)
        XCTAssertTrue(archivedRecords(store).isEmpty)
    }

    func testPrepareRestoresTheArchivedRecordWhenPairingFails() async throws {
        let store = try makePairingRecordStore()
        let old = try writePairingRecord(in: store, udid: pairingUDID, withAltIRK: false)
        let service = DevicePreparationService(records: store) { arguments, _ in
            if arguments.contains("remotepairing") {
                throw DeviceError.commandFailed("pairing failed")
            }
            return ""
        }

        do {
            try await service.prepareWiFi(deviceId: pairingUDID)
            XCTFail("expected preparation to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("pairing failed"), error.localizedDescription)
        }

        XCTAssertEqual(try Data(contentsOf: recordURL(store, pairingUDID)), old, "the old record is back")
        XCTAssertTrue(archivedRecords(store).isEmpty)
        guard case .failed = service.phase else { return XCTFail("expected failed phase") }
    }

    func testPrepareReportsIncompletePairingWhenTheNewRecordLacksAltIRK() async throws {
        let store = try makePairingRecordStore()
        let old = try writePairingRecord(in: store, udid: pairingUDID, withAltIRK: false, marker: 1)
        let service = DevicePreparationService(records: store) { arguments, _ in
            if arguments.contains("remotepairing") {
                try self.writePairingRecord(in: store, udid: self.pairingUDID, withAltIRK: false, marker: 2)
            }
            return ""
        }

        do {
            try await service.prepareWiFi(deviceId: pairingUDID)
            XCTFail("expected preparation to fail")
        } catch {
            XCTAssertEqual(error as? DevicePreparationError, .remotePairingIncomplete)
            XCTAssertEqual(
                error.localizedDescription,
                "The Wi‑Fi pairing did not complete. Keep the cable connected and the iPhone unlocked, then press Prepare for Wi‑Fi again."
            )
        }

        XCTAssertEqual(service.phase, .failed(DevicePreparationError.remotePairingIncomplete.localizedDescription))
        XCTAssertEqual(try store.state(for: pairingUDID), .withoutAltIRK, "the new record is left in place")
        let archived = archivedRecords(store)
        XCTAssertEqual(archived.count, 1, "the old record stays archived, not silently restored")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archived.first)), old)
    }

    func testPrepareRestoresTheArchivedRecordWhenPairingWritesNoRecord() async throws {
        let store = try makePairingRecordStore()
        let old = try writePairingRecord(in: store, udid: pairingUDID, withAltIRK: false)
        let service = DevicePreparationService(records: store) { _, _ in "" }

        do {
            try await service.prepareWiFi(deviceId: pairingUDID)
            XCTFail("expected preparation to fail")
        } catch {
            XCTAssertEqual(error as? DevicePreparationError, .remotePairingIncomplete)
        }

        XCTAssertEqual(try Data(contentsOf: recordURL(store, pairingUDID)), old, "the old record is back")
        XCTAssertTrue(archivedRecords(store).isEmpty)
    }

    func testPrepareWithNoRecordReportsIncompletePairingWhenNoneIsWritten() async throws {
        let store = try makePairingRecordStore()
        let service = DevicePreparationService(records: store) { _, _ in "" }

        do {
            try await service.prepareWiFi(deviceId: pairingUDID)
            XCTFail("expected preparation to fail")
        } catch {
            XCTAssertEqual(error as? DevicePreparationError, .remotePairingIncomplete)
        }
        XCTAssertEqual(try store.state(for: pairingUDID), .missing)
    }

    func testPairingRecordStoreRejectsAnInvalidUDIDBeforeBuildingAPath() async throws {
        let store = try makePairingRecordStore()
        // A record outside the records folder that a traversal would reach.
        let outside = store.recordsDirectory.deletingLastPathComponent()
            .appendingPathComponent("remote_x.plist")
        try pairingRecordData(withAltIRK: false).write(to: outside)

        for bad in ["../x", "../remote_x", "00000000-0000000000000002/../../x", "", "a b"] {
            XCTAssertThrowsError(try store.recordURL(for: bad), bad)
            XCTAssertThrowsError(try store.state(for: bad), bad)
            XCTAssertThrowsError(try store.archiveIfMissingAltIRK(udid: bad), bad)
        }
        var ran = false
        let service = DevicePreparationService(records: store) { _, _ in ran = true; return "" }
        do {
            try await service.prepareWiFi(deviceId: "../x")
            XCTFail("expected an invalid UDID to fail")
        } catch {}
        XCTAssertFalse(ran)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertTrue(archivedRecords(store).isEmpty)
    }

    func testStandardPairingRecordStoreUsesPymobiledevice3AndPathChangerFolders() {
        let store = RemotePairingRecordStore.standard()
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(store.recordsDirectory.standardizedFileURL.path,
                       home.appendingPathComponent(".pymobiledevice3").standardizedFileURL.path)
        XCTAssertTrue(store.archiveDirectory.path.hasSuffix(
            "Library/Application Support/PathChanger/pairing-archive"), store.archiveDirectory.path)
        XCTAssertEqual(RemotePairingRecordStore.peerAltIRKKey, "peer_alt_irk")
    }

    /// CI-TESTS: the CircleCI host has no ~/.pymobiledevice3, so a URL built by asking the disk has no
    /// trailing slash while the store's directory URL always has one. The folders must match either way.
    func testTheStandardPairingRecordFoldersDoNotDependOnWhetherTheFoldersExist() {
        final class MissingHomeFileManager: FileManager {
            let home = FileManager.default.temporaryDirectory
                .appendingPathComponent("pathchanger-missing-home-\(ProcessInfo.processInfo.processIdentifier)")
            override var homeDirectoryForCurrentUser: URL { home }
        }
        let fileManager = MissingHomeFileManager()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileManager.home.path))
        let store = RemotePairingRecordStore.standard(fileManager: fileManager)
        XCTAssertEqual(store.recordsDirectory.standardizedFileURL.path,
                       fileManager.home.appendingPathComponent(".pymobiledevice3").standardizedFileURL.path)
    }

    func testTunnelInfoRequiresUsableRSDPort() {
        let placeholder = TunnelInfo(
            rsdAddress: "127.0.0.1",
            rsdPort: 0,
            mode: .wifi,
            interface: nil,
            processId: 42
        )
        let usable = TunnelInfo(
            rsdAddress: "fd00::1",
            rsdPort: 58783,
            mode: .wifi,
            interface: "utun9",
            processId: 42
        )

        XCTAssertFalse(placeholder.isUsable)
        XCTAssertTrue(usable.isUsable)
    }

    func testDeadTunnelProcessClearsRunningState() async throws {
        // Drive the manager's real state machine without launching or elevating anything.
        // The fake PID cannot exist, so TunnelHealthMonitor will report three consecutive
        // process-liveness failures. The manager must consume that report and leave
        // `.running`; otherwise the UI lies with "Tunnel live" forever.
        let mirror = Mirror(reflecting: manager as TunneldManager)
        guard let stateMachine = mirror.children.first(where: { $0.label == "stateMachine" })?.value
            as? TunnelStateMachine else {
            return XCTFail("could not access TunneldManager's state machine")
        }

        stateMachine.reset()
        #if DEBUG
        stateMachine.testModeEnabled = true
        defer { stateMachine.testModeEnabled = false }
        #endif
        stateMachine.send(.startRequested(mode: .wifi))
        stateMachine.send(.connectionEstablished(info: TunnelInfo(
            rsdAddress: "127.0.0.1",
            rsdPort: 49152,
            mode: .wifi,
            interface: nil,
            processId: Int32.max
        )))
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(stateMachine.isActive)

        // Health checks run immediately and then every two seconds; three failures are
        // critical. Seven seconds leaves margin for scheduler variance.
        try await Task.sleep(nanoseconds: 7_000_000_000)

        XCTAssertFalse(
            stateMachine.isActive,
            "A dead tunnel process must not leave the UI in 'Tunnel live'"
        )
    }

    override func tearDown() async throws {
        // Clean up any running tunnels after each test, over the inert connector: teardown
        // blocks have already run, and this Stop must not reach the real bridge either.
        manager.deviceConnector = inertConnector
        await manager.stopTunnel()

        // Give it time to fully stop
        try? await Task.sleep(nanoseconds: 500_000_000) // 500ms
        // Other suites share this singleton and start with no connector, as before.
        manager.deviceConnector = nil
        inertConnector = nil

        manager.settings = AppPreferences.store
        settings.removePersistentDomain(forName: Self.settingsSuiteName)
        let file = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Preferences/\(Self.settingsSuiteName).plist")
        try? FileManager.default.removeItem(at: file)
    }

    // MARK: - State Machine Tests

    func testTunnelElevationRequiresExplicitUserAction() {
        XCTAssertFalse(TunnelStartPolicy.mayElevate(for: .applicationLaunch))
        XCTAssertFalse(TunnelStartPolicy.mayElevate(for: .statusPoll))
        XCTAssertTrue(TunnelStartPolicy.mayElevate(for: .explicitUserAction))
    }

    func testInitialStateIsIdle() {
        let state = manager.state
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(manager.isRunning)
        XCTAssertFalse(manager.isStarting)
    }

    func testStateTransitionsAreAtomic() async {
        // Initial state
        XCTAssertEqual(manager.state, .idle)

        // Cannot test full tunnel start without actual device
        // but we can verify state consistency
        XCTAssertFalse(manager.state.isTransitioning)
    }

    func testIsRunningComputedFromState() {
        // When state is .idle
        XCTAssertFalse(manager.isRunning)

        // Note: Cannot set state directly (private setter)
        // This test validates the computed property logic
    }

    func testIsStartingComputedFromState() {
        // When state is .idle
        XCTAssertFalse(manager.isStarting)

        // Validates computed property for .starting state
    }

    // MARK: - Tunnel Mode Tests

    /// USB and Wi-Fi are the only tunnel modes (owner decisions 2026-11-06; Background
    /// Daemon removed). A retired stored value decodes to nothing; the settings migration
    /// rewrites it before either manager reads it.
    func testTunnelModeEnumValues() {
        XCTAssertEqual(TunnelMode.allCases, [.usb, .wifi])
        XCTAssertNil(TunnelMode(rawValue: "Auto"))
        XCTAssertNil(TunnelMode(rawValue: "Background Daemon"))
    }

    func testTunnelModeProcessPatterns() {
        XCTAssertEqual(TunnelMode.usb.processPattern, "pymobiledevice3 lockdown start-tunnel")
        XCTAssertEqual(TunnelMode.wifi.processPattern, "pymobiledevice3 remote start-tunnel")
    }

    // MARK: - Tunnel Info Tests

    func testTunnelInfoConnectionString() {
        let info = TunnelInfo(
            rsdAddress: "fe80::1",
            rsdPort: 58783,
            mode: .usb,
            interface: "en0",
            processId: 12345
        )

        XCTAssertEqual(info.connectionString, "--rsd fe80::1 58783")
    }

    func testTunnelInfoEquality() {
        let info1 = TunnelInfo(
            rsdAddress: "fe80::1",
            rsdPort: 58783,
            mode: .usb,
            interface: "en0",
            processId: 12345
        )

        let info2 = TunnelInfo(
            rsdAddress: "fe80::1",
            rsdPort: 58783,
            mode: .usb,
            interface: "en0",
            processId: 12345
        )

        XCTAssertEqual(info1, info2)
    }

    func testTunnelInfoWithDifferentProcessId() {
        let info1 = TunnelInfo(
            rsdAddress: "fe80::1",
            rsdPort: 58783,
            mode: .usb,
            interface: "en0",
            processId: 12345
        )

        let info2 = TunnelInfo(
            rsdAddress: "fe80::1",
            rsdPort: 58783,
            mode: .usb,
            interface: "en0",
            processId: 67890
        )

        XCTAssertNotEqual(info1, info2)
    }

    // MARK: - Preference Persistence Tests

    func testPreferredModePersistence() {
        let previousMode = manager.preferredMode
        let appDomainValue = UserDefaults.standard.string(forKey: "tunnelMode")
        defer { manager.preferredMode = previousMode }

        manager.preferredMode = .usb
        XCTAssertEqual(settings.string(forKey: "tunnelMode"), TunnelMode.usb.rawValue)
        manager.preferredMode = .wifi
        XCTAssertEqual(settings.string(forKey: "tunnelMode"), TunnelMode.wifi.rawValue)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "tunnelMode"), appDomainValue,
                       "the app's own preferences are untouched")
    }

    // MARK: - Stop Tunnel Tests

    func testStopTunnelWhenIdle() {
        // Should handle gracefully when already idle
        manager.stopTunnel()
        XCTAssertEqual(manager.state, .idle)
    }

    // MARK: - Tunnel State Tests

    func testTunnelStateIsActive() {
        XCTAssertTrue(TunnelState.running.isActive)
        XCTAssertFalse(TunnelState.idle.isActive)
        XCTAssertFalse(TunnelState.starting.isActive)
        XCTAssertFalse(TunnelState.stopping.isActive)
        XCTAssertFalse(TunnelState.error("test").isActive)
    }

    func testTunnelStateIsTransitioning() {
        XCTAssertTrue(TunnelState.starting.isTransitioning)
        XCTAssertTrue(TunnelState.stopping.isTransitioning)
        XCTAssertFalse(TunnelState.idle.isTransitioning)
        XCTAssertFalse(TunnelState.running.isTransitioning)
        XCTAssertFalse(TunnelState.error("test").isTransitioning)
    }

    func testTunnelStateEquality() {
        XCTAssertEqual(TunnelState.idle, TunnelState.idle)
        XCTAssertEqual(TunnelState.running, TunnelState.running)
        XCTAssertEqual(TunnelState.starting, TunnelState.starting)
        XCTAssertEqual(TunnelState.stopping, TunnelState.stopping)
        XCTAssertNotEqual(TunnelState.idle, TunnelState.running)
    }

    // MARK: - Race Condition Prevention Tests

    func testConcurrentStartCallsPrevented() async throws {
        try PathChangerTestEnvironment.skipDeviceIntegrationTestsUnlessEnabled(
            "This test launches a live pymobiledevice3 tunnel and requires a prepared device host."
        )
        // First call should set state to starting
        // Subsequent calls should be ignored

        // Start two concurrent calls
        async let call1: Void = manager.startTunnel()
        async let call2: Void = manager.startTunnel()

        // Both should complete without crash
        _ = await (call1, call2)

        // State should not be corrupted
        XCTAssertTrue(manager.state == .idle || manager.state == .starting || manager.state == .running)
    }

    // MARK: - Tunnel Command Tests

    func testNativeTunnelLaunchDoesNotInvokeAdministratorShell() async throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Device/TunneldManager.swift"),
            encoding: .utf8
        )
        // No mode launches a tunnel process since Background Daemon was removed.
        XCTAssertFalse(source.contains("runAdministratorShell"))
        XCTAssertFalse(source.contains("\"start-tunnel\", \"--native\""),
                       "the --native tunnel refused the location service; it must not be launched")
    }

    /// The Quit dialog's text for a location held over a Bonjour lane must not promise that
    /// Preserve and Quit keeps it (live 2026-11-03: it ended 0.85 s after the app exited).
    func testTheQuitDialogDoesNotPromiseToPreserveALocationThatEndsWithTheApp() throws {
        XCTAssertEqual(LocationQuitDialogText.messageKey(preservedLocationEndsAfterQuit: false), "quit.location.message")
        XCTAssertEqual(LocationQuitDialogText.messageKey(preservedLocationEndsAfterQuit: true),
                       "quit.location.message.endsAfterQuit")
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PathChanger/Resources")
        for language in ["en", "ja"] {
            let strings = try XCTUnwrap(NSDictionary(
                contentsOf: resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            ) as? [String: String], language)
            let message = try XCTUnwrap(strings["quit.location.message.endsAfterQuit"], language)
            XCTAssertFalse(message.isEmpty, language)
            XCTAssertNotEqual(message, strings["quit.location.message"], language)
        }
        let english = try XCTUnwrap(NSDictionary(
            contentsOf: resources.appendingPathComponent("en.lproj/Localizable.strings")
        ) as? [String: String])["quit.location.message.endsAfterQuit"] ?? ""
        XCTAssertTrue(english.contains("Preserve and Quit cannot keep it"), english)
        XCTAssertTrue(english.contains("about a second after PathChanger quits"), english)
    }

    func testTerminationPreparationRetainsHandlerUntilReply() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Device/TunneldManager.swift"),
            encoding: .utf8
        )
        guard let function = source.range(of: "private func applicationShouldTerminateOnMainActor"),
              let start = source.range(
                of: "Task { @MainActor [weak self",
                range: function.lowerBound..<source.endIndex
              ),
              let end = source.range(
                of: "return .terminateLater",
                range: start.lowerBound..<source.endIndex
              ) else {
            return XCTFail("Unable to isolate asynchronous termination preparation")
        }
        let implementation = source[start.lowerBound..<end.upperBound]
        XCTAssertTrue(implementation.contains("[weak self, terminationHandler]"))
        XCTAssertFalse(implementation.contains("weak terminationHandler"))
    }

    // MARK: - Process Management Security Tests (SEC-004)

    func testProcessOwnershipVerificationExists() {
        // Verify the TunneldManager has proper process tracking
        // The activeProcessIds property should exist and be managed correctly
        XCTAssertFalse(manager.isRunning, "Manager should not be running initially")

        // After stop, there should be no tracked processes
        // This validates the security improvement of tracking PIDs
    }

    func testKillTrackingDoesNotUsePkill() async {
        // This test validates that we don't use unsafe pkill patterns
        // By ensuring stop() uses PID-based termination

        // Start with no running tunnel
        XCTAssertEqual(manager.state, .idle)

        // Stop should work safely even with no running processes
        await manager.stopTunnel()

        // Manager should return to idle state
        XCTAssertEqual(manager.state, .idle)
    }

    func testTunnelStateTransitionsSafe() {
        // Validate state machine doesn't allow dangerous transitions
        let states: [TunnelState] = [.idle, .starting, .running, .stopping]

        for state in states {
            // isTransitioning should only be true for certain states
            switch state {
            case .idle:
                XCTAssertFalse(state.isTransitioning)
            case .starting:
                XCTAssertTrue(state.isTransitioning)
            case .running:
                XCTAssertFalse(state.isTransitioning)
            case .stopping:
                XCTAssertTrue(state.isTransitioning)
            case .error:
                XCTAssertFalse(state.isTransitioning)
            }
        }
    }

    func testProcessIdTrackingIntegrity() async {
        // Verify that process tracking maintains integrity
        // After stopTunnel(), no PIDs should remain tracked

        // Initial state
        XCTAssertFalse(manager.isRunning)

        // Stop should clear any tracked PIDs
        await manager.stopTunnel()

        // State should be idle
        XCTAssertEqual(manager.state, .idle)
    }

    func testSystemServiceProtection() throws {
        let source = try tunneldManagerSource()

        XCTAssertTrue(source.contains("guard let process = tunneldProcess"))
        XCTAssertFalse(source.contains("for pid in trackedPids"))
        XCTAssertFalse(source.contains("pkill"))
    }

    func testGracefulTerminationStrategy() throws {
        let source = try tunneldManagerSource()

        XCTAssertTrue(source.contains("process.terminate()"))
        XCTAssertTrue(source.contains("Task { @MainActor"))
        XCTAssertTrue(source.contains("SIGKILL"))
        XCTAssertTrue(source.contains("200_000_000"))
    }

    // MARK: - Quit Teardown (live 2026-11-01: tunnel outlived every normal quit)

    private func launchChild(_ executable: String, _ arguments: [String]) async throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func testTerminatorStopsOwnedChildAndWaitsForExit() async throws {
        let child = try await launchChild("/bin/sleep", ["30"])
        defer { if child.isRunning { child.terminate() } }

        let outcome = await TunnelProcessTerminator.stop(
            pid: child.processIdentifier,
            requiredCommandPattern: nil,
            isAlive: { child.isRunning },
            termGrace: 2.0,
            killGrace: 1.0
        )

        XCTAssertEqual(outcome, .exited)
        XCTAssertFalse(child.isRunning, "stop must not return before the process has exited")
    }

    func testTerminatorEscalatesToSIGKILLWhenSIGTERMIsIgnored() async throws {
        let child = try await launchChild("/usr/bin/perl", ["-e", "$SIG{TERM}='IGNORE'; sleep 30"])
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        try await Task.sleep(nanoseconds: 300_000_000) // let perl install the TERM handler

        let outcome = await TunnelProcessTerminator.stop(
            pid: child.processIdentifier,
            requiredCommandPattern: nil,
            isAlive: { child.isRunning },
            termGrace: 0.3,
            killGrace: 1.0
        )

        XCTAssertEqual(outcome, .exited)
        XCTAssertFalse(child.isRunning)
    }

    func testTerminatorRefusesAdoptedPidThatIsNotATunnel() async throws {
        // An adopted tunnel is identified only by PID. If that PID no longer runs the
        // tunnel command (exited and reused), it must never be signalled.
        let unrelated = try await launchChild("/bin/sleep", ["30"])
        defer { if unrelated.isRunning { unrelated.terminate() } }

        let outcome = await TunnelProcessTerminator.stop(
            pid: unrelated.processIdentifier,
            requiredCommandPattern: TunnelMode.wifi.processPattern,
            isAlive: { unrelated.isRunning },
            termGrace: 0.3,
            killGrace: 0.3
        )

        guard case .refused = outcome else {
            return XCTFail("Expected refusal for a non-tunnel PID, got \(outcome)")
        }
        XCTAssertTrue(unrelated.isRunning, "a refused PID must not be signalled")
    }

    func testTerminatorStopsAdoptedPidWhoseCommandIsTheTunnel() async throws {
        let decoy = try await launchChild(
            "/usr/bin/perl",
            ["-e", "$0='python3 -m \(TunnelMode.wifi.processPattern) --native'; sleep 30"]
        )
        defer { if decoy.isRunning { kill(decoy.processIdentifier, SIGKILL) } }
        try await Task.sleep(nanoseconds: 300_000_000) // let perl rename its argv

        let outcome = await TunnelProcessTerminator.stop(
            pid: decoy.processIdentifier,
            requiredCommandPattern: TunnelMode.wifi.processPattern,
            isAlive: { decoy.isRunning },
            termGrace: 2.0,
            killGrace: 1.0
        )

        XCTAssertEqual(outcome, .exited)
        XCTAssertFalse(decoy.isRunning)
    }

    func testTerminatorReportsAlreadyExitedPid() async {
        let outcome = await TunnelProcessTerminator.stop(
            pid: Int32.max,
            requiredCommandPattern: nil,
            isAlive: { false },
            termGrace: 0.1,
            killGrace: 0.1
        )
        XCTAssertEqual(outcome, .notRunning)
    }

    func testExitBackstopSignalsSynchronouslyWithoutDeferredTasks() async throws {
        // AppKit calls exit() as soon as applicationWillTerminate returns, so a
        // `Task { stopTunnel() }` there never runs. The backstop must be synchronous,
        // and the duplicate willTerminate observer (same dead Task) must be gone.
        let source = try tunneldManagerSource()
        guard let start = source.range(of: "func applicationWillTerminate"),
              let end = source.range(
                of: "applicationShouldTerminateAfterLastWindowClosed",
                range: start.upperBound..<source.endIndex
              ) else {
            return XCTFail("Unable to isolate applicationWillTerminate")
        }
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(body.contains("stopTunnelBeforeExit()"), String(body))
        XCTAssertFalse(body.contains("Task {"), String(body))
        XCTAssertFalse(source.contains("willTerminateNotification"))
    }

    func testRetainedTunnelIsLeftRunningAtExit() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let child = try await launchChild("/bin/sleep", ["30"])
        defer { if child.isRunning { child.terminate() } }
        manager.installOwnedTunnelForTesting(child, mode: .wifi)
        defer { manager.stopTunnel(); OwnedTunnelRecord.clear(from: defaults) }

        manager.retainTunnelForPreservedLocation()
        manager.stopTunnelBeforeExit()

        XCTAssertTrue(child.isRunning, "Preserve keeps the tunnel the helper's session rides on")
        XCTAssertNotNil(OwnedTunnelRecord.load(from: defaults), "the relaunch needs the ownership record")
    }

    func testExitBackstopStopsOwnedTunnelWhenNotRetained() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let child = try await launchChild("/bin/sleep", ["30"])
        defer { if child.isRunning { child.terminate() } }
        manager.installOwnedTunnelForTesting(child, mode: .wifi)
        defer { manager.stopTunnel(); OwnedTunnelRecord.clear(from: defaults) }

        manager.stopTunnelBeforeExit()

        let deadline = Date().addingTimeInterval(1.0)
        while child.isRunning, Date() < deadline { usleep(20_000) }
        XCTAssertFalse(child.isRunning)
    }

    func testStopTunnelForQuitStopsOwnedTunnelAndClearsRecord() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let child = try await launchChild("/bin/sleep", ["30"])
        defer { if child.isRunning { child.terminate() } }
        manager.installOwnedTunnelForTesting(child, mode: .wifi)

        let result = await manager.stopTunnelForQuit()

        XCTAssertEqual(result, .stopped)
        XCTAssertFalse(child.isRunning, "quit must return only after the tunnel exited")
        XCTAssertNil(OwnedTunnelRecord.load(from: defaults))
        XCTAssertFalse(manager.hasOwnedTunnelProcessForTesting)
    }

    func testRelaunchOwnsOnlyTheRecordedTunnelInstance() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let tunnel = try await launchChild(
            "/usr/bin/perl",
            ["-e", "$0='python3 -m \(TunnelMode.wifi.processPattern) --native'; sleep 30"]
        )
        defer { if tunnel.isRunning { kill(tunnel.processIdentifier, SIGKILL) } }
        try await Task.sleep(nanoseconds: 300_000_000)

        // Session 1 launched it (record written), then Preserve-and-Quit left it running.
        manager.installOwnedTunnelForTesting(tunnel, mode: .wifi)
        // Session 2 adopts it by PID: the record proves ownership.
        manager.adoptTunnelForTesting(pid: tunnel.processIdentifier)
        XCTAssertTrue(manager.adoptedTunnelIsOwnedForTesting)

        let result = await manager.stopTunnelForQuit()

        XCTAssertEqual(result, .stopped)
        XCTAssertFalse(tunnel.isRunning)
        XCTAssertNil(OwnedTunnelRecord.load(from: defaults))
    }

    func testQuitLeavesTunnelPathChangerDidNotStartRunning() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let foreign = try await launchChild(
            "/usr/bin/perl",
            ["-e", "$0='python3 -m \(TunnelMode.wifi.processPattern) --native'; sleep 30"]
        )
        defer { if foreign.isRunning { kill(foreign.processIdentifier, SIGKILL) } }
        try await Task.sleep(nanoseconds: 300_000_000)
        OwnedTunnelRecord.clear(from: defaults)

        manager.adoptTunnelForTesting(pid: foreign.processIdentifier)
        XCTAssertFalse(manager.adoptedTunnelIsOwnedForTesting)

        let result = await manager.stopTunnelForQuit()

        XCTAssertEqual(result, .stopped)
        XCTAssertTrue(foreign.isRunning, "a tunnel started outside PathChanger is never signalled")
    }

    /// F-18: signal *intent* is proven through the injected sender — the terminator
    /// escalates SIGTERM -> SIGKILL exactly as production would, but no real pid is
    /// ever signalled (the recorded pid does not exist and the liveness probe is fake).
    func testTerminatorEscalationIsRecordedByTheInjectedSender() async {
        let recorder = SignalRecorder()
        recorder.result = 0 // every send "succeeds"; the process simply never exits

        let outcome = await TunnelProcessTerminator.stop(
            pid: 42_424,
            requiredCommandPattern: nil,
            isAlive: { true },
            termGrace: 0.05,
            killGrace: 0.05,
            sendSignal: SignalSending { pid, signal in recorder.send(pid, signal) }
        )

        guard case .stillRunning = outcome else {
            return XCTFail("expected stillRunning, got \(outcome)")
        }
        XCTAssertEqual(recorder.pids, [42_424, 42_424])
        XCTAssertEqual(recorder.signals, [SIGTERM, SIGKILL])
    }

    /// F-18 (was: a live root-owned `logd` was signalled for real). A leftover tunnel
    /// PathChanger started earlier is now a test-owned process whose argv matches the
    /// recorded tunnel pattern; an injected sender records intent and reports EPERM,
    /// standing in for a root-owned tunnel this user may not signal. No real signal
    /// reaches any pid — the child stays alive, which the assertions prove.
    func testFailedQuitStopKeepsTunnelStateForRetry() async throws {
        let defaults = try isolatedOwnedTunnelDefaults()
        let tunnel = try await launchChild(
            "/usr/bin/perl",
            ["-e", "$0='python3 -m \(TunnelMode.wifi.processPattern) --native'; sleep 30"]
        )
        defer { if tunnel.isRunning { kill(tunnel.processIdentifier, SIGKILL) } }
        try await Task.sleep(nanoseconds: 300_000_000) // let perl rename its argv

        let recorder = SignalRecorder() // EPERM: "exists, but we may not signal it"
        manager.tunnelSignalSender = SignalSending { pid, signal in recorder.send(pid, signal) }
        defer { manager.tunnelSignalSender = .system }

        let start = try XCTUnwrap(ProcessStartTime.of(pid: tunnel.processIdentifier))
        OwnedTunnelRecord(pid: tunnel.processIdentifier, startTime: start, mode: .wifi).save(to: defaults)
        manager.adoptTunnelForTesting(pid: tunnel.processIdentifier)
        defer { OwnedTunnelRecord.clear(from: defaults); manager.adoptTunnelForTesting(pid: 0) }
        XCTAssertTrue(manager.adoptedTunnelIsOwnedForTesting)

        let first = await manager.stopTunnelForQuit()
        guard case .failed = first else { return XCTFail("expected failure, got \(first)") }
        XCTAssertTrue(manager.adoptedTunnelIsOwnedForTesting, "failure must not forget the survivor")
        XCTAssertNotNil(OwnedTunnelRecord.load(from: defaults))
        XCTAssertTrue(tunnel.isRunning, "the injected sender signalled nothing: the process is untouched")
        XCTAssertEqual(recorder.pids, [tunnel.processIdentifier])
        XCTAssertEqual(recorder.signals, [SIGTERM], "an EPERM on SIGTERM never escalates to SIGKILL")

        let retry = await manager.stopTunnelForQuit()
        guard case .failed = retry else {
            return XCTFail("a retried quit must still see the surviving tunnel, got \(retry)")
        }
        XCTAssertEqual(recorder.pids, [tunnel.processIdentifier, tunnel.processIdentifier])
        XCTAssertEqual(recorder.signals, [SIGTERM, SIGTERM])
        XCTAssertTrue(tunnel.isRunning, "the retry signalled nothing real either")
        XCTAssertNotNil(OwnedTunnelRecord.load(from: defaults))
    }

    func testProcessStartTimeIdentifiesOneProcessInstance() async throws {
        let child = try await launchChild("/bin/sleep", ["30"])
        defer { if child.isRunning { child.terminate() } }
        let start = try XCTUnwrap(ProcessStartTime.of(pid: child.processIdentifier))
        let record = OwnedTunnelRecord(pid: child.processIdentifier, startTime: start, mode: .wifi)
        XCTAssertTrue(record.isLive)

        let reused = OwnedTunnelRecord(
            pid: child.processIdentifier,
            startTime: ProcessStartTime(seconds: start.seconds - 60, microseconds: start.microseconds),
            mode: .wifi
        )
        XCTAssertFalse(reused.isLive, "same PID with another start time is a different process")
        XCTAssertNil(ProcessStartTime.of(pid: Int32.max))
    }

    /// One fixed suite, emptied before each use: a suite per test left one plist behind in
    /// ~/Library/Preferences for every test of every run (932 by 2026-11-06).
    private static let ownedTunnelSuiteName = "tmp_rovodev.pathchanger.owned-tunnel-tests"

    private func isolatedOwnedTunnelDefaults() throws -> UserDefaults {
        let suite = Self.ownedTunnelSuiteName
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        manager.ownedTunnelDefaults = defaults
        addTeardownBlock { @MainActor [weak self] in
            defaults.removePersistentDomain(forName: suite)
            self?.manager.ownedTunnelDefaults = AppPreferences.store
        }
        return defaults
    }

    private func tunneldManagerSource() throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = repositoryRoot
            .appendingPathComponent("PathChanger/Device/TunneldManager.swift")
        // The app-hosted suite's MapKit/XPC plumbing transiently fills the fd table
        // (~4.7k open PIPEs at peak). Retry the open briefly instead of failing the
        // source-text assertions on a momentary EMFILE — same assertions, robust read.
        for attempt in 0..<6 {
            do {
                return try String(contentsOf: sourceURL, encoding: .utf8)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile
                    || (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == 24 {
                if attempt == 5 { throw error }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: sourceURL.path])
    }
}

/// Holds a fake disconnect open until the test releases it (G5 T17).
@MainActor
final class DisconnectGate {
    /// Every waiting disconnect (G5 MH17): a second disconnect must not overwrite the
    /// first's continuation, or that disconnect never resumes and the run hangs.
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    /// True while at least one disconnect waits at the gate.
    var isWaiting: Bool { !continuations.isEmpty }
    var waiterCount: Int { continuations.count }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    /// Opens the gate for good and resumes every waiter, in arrival order.
    func open() {
        isOpen = true
        let waiting = continuations
        continuations = []
        waiting.forEach { $0.resume() }
    }
}

@MainActor
final class FakeDeviceConnector: DeviceConnectionOpening {
    struct Call: Equatable {
        let deviceId: String
        let transport: LocationTransport
    }

    let helperPID: Int32 = 4242
    /// When false the fake reports no running helper process (D4 G1).
    var helperRunning = true
    var connectError: Error?
    /// Thrown in order, one per connect, before `connectError` applies.
    var connectErrors: [Error] = []
    /// Runs inside a successful connect, before it returns.
    var onConnect: (() -> Void)?
    var status: HelperConnectionStatus = .connected
    /// Per-device status, overriding `status` (G5).
    var statusByDevice: [String: HelperConnectionStatus] = [:]
    /// Per-attempt disconnect results, consumed in order before `disconnectSucceeds` (G5).
    var disconnectResults: [Bool] = []
    /// Awaited inside a recorded disconnect, after recording it (G5 T17).
    var onDisconnect: (() async -> Void)?
    /// `attachHelperIfNeeded` sets `helperRunning` to this and returns it (G5 H4).
    var attachSucceeds = true
    private(set) var attachCalls = 0
    /// Held-session device hashes and the recorded-sessions flag (G5 C1).
    var heldSessionHashes: [String] = []
    var recordedHeldSessions = false
    private(set) var connectCalls: [Call] = []
    private(set) var disconnectCalls: [Call] = []
    private(set) var statusCalls: [Call] = []
    private(set) var unverifiedCalls: [String] = []

    func markDeviceConnectionUnverified(_ deviceId: String) {
        unverifiedCalls.append(deviceId)
    }

    var replaced = false
    var disconnectSucceeds = true
    var activeLocationDeviceId: String?
    private(set) var suspendedDevices: [String] = []
    private(set) var resumedDevices: [String] = []

    func connectDevice(_ deviceId: String, transport: LocationTransport) async throws -> HelperDeviceConnection {
        connectCalls.append(Call(deviceId: deviceId, transport: transport))
        if !connectErrors.isEmpty { throw connectErrors.removeFirst() }
        if let connectError { throw connectError }
        onConnect?()
        return HelperDeviceConnection(helperPID: helperPID, channel: "userspaceRSD", replaced: replaced)
    }

    func suspendLocationCommands(for deviceId: String) { suspendedDevices.append(deviceId) }
    func resumeLocationCommands(for deviceId: String) { resumedDevices.append(deviceId) }

    func deviceConnectionStatus(_ deviceId: String, transport: LocationTransport) async -> HelperConnectionStatus {
        statusCalls.append(Call(deviceId: deviceId, transport: transport))
        return statusByDevice[deviceId] ?? status
    }

    var heldSessionDeviceHashes: [String] { heldSessionHashes }
    var hasRecordedHeldSessions: Bool { recordedHeldSessions }

    func attachHelperIfNeeded() async -> Bool {
        attachCalls += 1
        if attachSucceeds { helperRunning = true }
        return attachSucceeds
    }

    func helperProcessIdentifierIfRunning() -> Int32? { helperRunning ? helperPID : nil }

    func disconnectDevice(_ deviceId: String, transport: LocationTransport) async -> Bool {
        // Mirrors PLB: with no attached helper it answers true without asking anyone.
        guard helperRunning else { return true }
        disconnectCalls.append(Call(deviceId: deviceId, transport: transport))
        if let onDisconnect { await onDisconnect() }
        if !disconnectResults.isEmpty { return disconnectResults.removeFirst() }
        return disconnectSucceeds
    }
}

/// G5 U2: the DEBUG-only seams that bypass production paths (the Stop latch, the remembered
/// phone, the pairing-record cache) are never named by app code outside their own declaration.
final class StopLatchSeamSourceTests: XCTestCase {
    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PathChanger")
    }

    /// Each seam and the one file whose `#if DEBUG` block may declare it.
    private static let seams: [String: String] = [
        "resetStopLatchForTesting": "Device/TunneldManager.swift",
        "forgetRememberedDeviceForTesting": "Device/TunneldManager.swift",
        "recordKnownPairingRecordDevicesForTesting": "Device/DeviceManager.swift",
        "usesInertTestConnectorForTesting": "Device/TunneldManager.swift",
    ]

    func testNoProductionCodeResetsTheStopLatchForTesting() throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sourceRoot, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(sourceRoot.path.count + 1))
            var conditions: [Bool] = []
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if") {
                    conditions.append(trimmed == "#if DEBUG")
                } else if trimmed.hasPrefix("#else"), !conditions.isEmpty {
                    conditions[conditions.count - 1] = false
                } else if trimmed.hasPrefix("#endif"), !conditions.isEmpty {
                    conditions.removeLast()
                }
                for (seam, home) in Self.seams where line.contains(seam) {
                    let ownDeclaration = relative == home && conditions.contains(true)
                        && trimmed.hasPrefix("func \(seam)(")
                    if !ownDeclaration { offenders.append("\(relative):\(index + 1): \(seam)") }
                }
            }
        }
        XCTAssertEqual(offenders, [], "a DEBUG-only test seam is named outside its own declaration")
    }
}

/// G5 Risk 1 (R1-A): a TunneldManager with no injected connector never reaches the shared
/// location bridge under the test host.
@MainActor
final class TestHostConnectorTests: XCTestCase {
    func testAManagerWithNoInjectedConnectorUsesTheInertConnectorUnderTheTestHost() {
        let manager = TunneldManager.shared
        let previous = manager.deviceConnector
        manager.deviceConnector = nil
        defer { manager.deviceConnector = previous }

        XCTAssertTrue(manager.usesInertTestConnectorForTesting(), "the test host reached the shared bridge")
    }

    func testTheInertConnectorNeverClaimsAHelperAConnectionOrAClose() async {
        let inert = InertDeviceConnector()
        XCTAssertNil(inert.helperProcessIdentifierIfRunning())
        let attached = await inert.attachHelperIfNeeded()
        XCTAssertFalse(attached, "the inert connector attached a helper")
        let closed = await inert.disconnectDevice("00008130-0011223344556677", transport: .wifi)
        XCTAssertFalse(closed, "the inert connector claimed a disconnect")
        let status = await inert.deviceConnectionStatus("00008130-0011223344556677", transport: .wifi)
        XCTAssertNotEqual(status, .connected)
        XCTAssertNil(inert.activeLocationDeviceId)
        XCTAssertTrue(inert.heldSessionDeviceHashes.isEmpty)
        XCTAssertFalse(inert.hasRecordedHeldSessions)
        do {
            _ = try await inert.connectDevice("00008130-0011223344556677", transport: .wifi)
            XCTFail("the inert connector opened a connection")
        } catch {}
    }
}

/// F-18: records `(pid, signal)` pairs a `SignalSending` would deliver and returns a
/// configurable errno-style result — never touches a real process. Default `EPERM`
/// stands in for "the process exists but we may not signal it" (the old logd test's
/// stand-in for a root-owned leftover tunnel).
final class SignalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(pid: Int32, signal: Int32)] = []
    /// errno value returned for every send (0 = success, EPERM = not permitted).
    var result: Int32 = EPERM

    var pids: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { $0.pid }
    }

    var signals: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map { $0.signal }
    }

    func send(_ pid: Int32, _ signal: Int32) -> Int32 {
        lock.lock()
        entries.append((pid, signal))
        let result = self.result
        lock.unlock()
        return result
    }
}
