//
//  DeveloperDiskImagePreparer.swift
//  PathChanger
//
//  Ensures the personalized Developer Disk Image is mounted before DVT
//  location injection. Live-established 2026-10-31: on iOS 27.2 with no DDI
//  mounted, DVT location injection completes without error but silently does
//  not apply; an auto-mount fixes it (~30 s incl. cryptex download).
//

import Foundation

/// What the location helper reported about the Developer Disk Image, asked over the
/// device connection it holds.
enum HelperDiskImageStatus: Equatable, Sendable {
    case mounted
    case notMounted
    /// No helper, no held connection for the device, or the helper could not ask. The
    /// preparer opens the helper's connection for the first two (once) and otherwise
    /// fails the check: there is no command-path fallback (Part C S2b, OA12).
    case unavailable(String)

    /// The helper's words for "it holds no connection for this device" and "it is not
    /// running". Only these mean that opening the helper's connection could let it answer.
    static let notConnectedDetail = "not connected"
    static let helperNotRunningDetail = "location helper is not running"
}

/// The outcome of a helper auto-mount over its device connection.
enum HelperDiskImageMountResult: Equatable, Sendable {
    case mounted
    /// The helper asked the phone and the mount failed: a preparation failure.
    case failed(String)
    /// The helper is not running, no longer holds the connection, or could not mount over
    /// the connection it holds (`RSDRequiredError` over usbmux direct on iOS 27+): a
    /// preparation failure too, since nothing here shows the connection was lost.
    case unavailable(String)
}

/// What opening the helper's device connection for the Developer Disk Image check did.
/// The classification is the helper's typed result, never parsed from its text (S2b).
enum HelperDiskImageConnectResult: Equatable, Sendable {
    case connected
    /// The helper cannot reach the phone right now (`PersistentBridgeError.deviceNotVisible`):
    /// a connection loss, as on the injection path. Not proof that the phone is gone.
    case deviceNotVisible(String)
    /// macOS blocks the helper's local network access: no evidence about the phone.
    case localNetworkBlocked(String)
    /// Stop Tunnel blocked this device's location commands, so nothing was opened.
    case stoppedByUser
    /// Any other failure to open the connection.
    case failed(String)
}

/// The helper's DDI commands for one UDID; injected so tests need no real bridge.
struct HelperDiskImageChannel: Sendable {
    let status: @Sendable (String) async -> HelperDiskImageStatus
    let mount: @Sendable (String) async -> HelperDiskImageMountResult
    /// Opens the helper's unprivileged device connection (the path Start and every Move
    /// use). Nil: never opened.
    let connect: (@Sendable (String) async -> HelperDiskImageConnectResult)?

    init(
        status: @escaping @Sendable (String) async -> HelperDiskImageStatus,
        mount: @escaping @Sendable (String) async -> HelperDiskImageMountResult,
        connect: (@Sendable (String) async -> HelperDiskImageConnectResult)? = nil
    ) {
        self.status = status
        self.mount = mount
        self.connect = connect
    }
}

/// Ensures the personalized Developer Disk Image is mounted on the device.
///
/// DDI mount status is device readiness, not connection state: a mount failure
/// must surface as an honest application failure, never as a connection loss.
///
/// Only the location helper is asked, over the transport-enforced connection it holds
/// (Part C S2b, OA12). The CLI `mounter` path it used to fall back to selected the device
/// by UDID only, so it could not show which transport it used; it is gone from every
/// connection path, Move included. Classification of a helper that cannot answer:
/// - it cannot reach the phone (`deviceNotVisible` from opening its connection): a
///   connection loss, `PersistentBridgeError.deviceNotVisible`, as on the injection path;
/// - Stop Tunnel blocked the device: a cancellation (nothing was sent);
/// - anything else, a Local Network block and "not connected" included: a preparation
///   failure, `PreparationError.helperUnavailable`, which keeps the helper's detail.
///
/// Known limitation (S2b): over the helper's usbmux-direct lane, iOS 27+ answers a mount
/// with `RSDRequiredError`. The CLI used to retry over a tunnel; now that is a preparation
/// failure. Device test D18 exercises it.
actor DeveloperDiskImagePreparer {
    enum PreparationError: Error, LocalizedError, Equatable {
        case mountFailed(String)
        /// The helper could not check or mount the image, and nothing shows the connection
        /// was lost. Carries the helper's own detail for diagnostics.
        case helperUnavailable(String)

        /// The frozen Part C r5 text (§3.7 rule 6) for a helper that cannot answer.
        static let helperUnavailableText =
            "PathChanger couldn't check whether the iPhone is ready for location. Press Move again, or reconnect."

        var errorDescription: String? {
            switch self {
            case .mountFailed(let output):
                return "Developer Disk Image mount failed: \(output)"
            case .helperUnavailable:
                return Self.helperUnavailableText
            }
        }

        var failureReason: String? {
            switch self {
            case .mountFailed(let output), .helperUnavailable(let output):
                return output
            }
        }
    }

    private let helper: HelperDiskImageChannel
    private var mountedUDIDs: Set<String> = []

    init(helper: HelperDiskImageChannel) {
        self.helper = helper
    }

    /// Production: the shared location helper, asked with the same transport hint its
    /// connection was opened with. Its status and mount never start the helper; its
    /// connect opens the helper's unprivileged connection like Move does.
    static func live(deviceManager: DeviceManager) -> DeveloperDiskImagePreparer {
        DeveloperDiskImagePreparer(
            helper: HelperDiskImageChannel(
                status: { @MainActor udid in
                    await PersistentLocationBridge.shared.ddiStatus(
                        deviceId: udid, transport: deviceManager.helperConnectTransport(for: udid))
                },
                mount: { @MainActor udid in
                    await PersistentLocationBridge.shared.ddiMount(
                        deviceId: udid, transport: deviceManager.helperConnectTransport(for: udid))
                },
                connect: { @MainActor udid in
                    await PersistentLocationBridge.shared.openDeviceConnectionForDiskImage(
                        udid, transport: deviceManager.helperConnectTransport(for: udid))
                }
            )
        )
    }

    func isDeveloperDiskImageMounted(udid: String) async throws -> Bool {
        try await mountStatus(udid: udid)
    }

    /// Whether the image is mounted, as the helper answers it. Throws when it cannot.
    private func mountStatus(udid: String) async throws -> Bool {
        if mountedUDIDs.contains(udid) { return true }
        switch try await helperStatus(udid: udid) {
        case .mounted:
            // An image already mounted is cached like one this preparer mounted: the status
            // check ran before every hop, point and joystick tick (live 2026-11-01).
            // `forget` drops it when the connection is lost (a reboot unmounts).
            mountedUDIDs.insert(udid)
            return true
        case .notMounted:
            return false
        case .unavailable(let detail):
            throw unavailable(detail, step: "status")
        }
    }

    /// The helper's answer. The gate runs before anything opened the helper's connection
    /// in Move after a loss and in the recovery burst (review 2026-11-03 issue 3): when the
    /// helper holds no connection (or is not running), open it through the same path Start
    /// and every Move use, then ask again.
    private func helperStatus(udid: String) async throws -> HelperDiskImageStatus {
        let first = await helper.status(udid)
        guard case .unavailable(let detail) = first,
              detail == HelperDiskImageStatus.notConnectedDetail
                || detail == HelperDiskImageStatus.helperNotRunningDetail,
              let connect = helper.connect else { return first }
        Logger.info("[Preparation] The helper holds no device connection yet; opening it before the Developer Disk Image check", category: .device)
        switch await connect(udid) {
        case .connected:
            return await helper.status(udid)
        case .deviceNotVisible(let reason):
            Logger.info("[Preparation] The helper cannot reach the iPhone: a connection loss", category: .device)
            throw PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(reason)
        case .stoppedByUser:
            Logger.info("[Preparation] Stop Tunnel blocked the device connection; nothing is checked or sent", category: .device)
            throw CancellationError()
        case .localNetworkBlocked(let reason):
            throw unavailable("macOS blocks the location helper's local network access: \(reason)", step: "connect")
        case .failed(let reason):
            throw unavailable(reason, step: "connect")
        }
    }

    /// Whether the image is known mounted (no check would run).
    func isKnownMounted(udid: String) -> Bool {
        mountedUDIDs.contains(udid)
    }

    func ensureMounted(udid: String) async throws {
        if try await mountStatus(udid: udid) { return }
        switch await helper.mount(udid) {
        case .mounted:
            mountedUDIDs.insert(udid)
        case .failed(let message):
            throw PreparationError.mountFailed(String(message.suffix(300)))
        case .unavailable(let detail):
            throw unavailable(detail, step: "mount")
        }
    }

    /// Re-check the mount next time (the device connection was lost).
    func forget(udid: String) {
        mountedUDIDs.remove(udid)
    }

    /// A helper that cannot answer, logged with its detail (identifiers redacted).
    private func unavailable(_ detail: String, step: String) -> PreparationError {
        Logger.error(
            "[Preparation] The helper could not answer the Developer Disk Image \(step): "
                + LogRedaction.redactingDeviceIdentifiers(detail),
            category: .device
        )
        return .helperUnavailable(String(detail.suffix(300)))
    }
}
