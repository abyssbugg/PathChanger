//
//  SystemDiagnostics.swift
//  PathChanger
//
//  The checks behind Settings > Diagnostics. They are read-only: they never send or clear
//  a location, never start or stop a tunnel or the location helper, and never open a
//  device connection. Device state comes from what the app already holds; the only
//  device question asked is the helper's Developer Disk Image status over a connection
//  that is already open. usbmuxd is asked only for its own device list (`usbmux list
//  --simple`, which opens no lockdown session on the phones it lists). Commands run
//  through a bounded runner and a check passes only when its command exited 0.
//

import Foundation

/// Runs one Diagnostics command. `BoundedProcessRunner` is the production conformer.
protocol DiagnosticsCommandRunning: Sendable {
    func run(executable: String, arguments: [String]) async -> BoundedProcessResult
    func runSeparatingStreams(executable: String, arguments: [String]) async -> BoundedSeparatedProcessResult
}

extension DiagnosticsCommandRunning {
    func runSeparatingStreams(executable: String, arguments: [String]) async -> BoundedSeparatedProcessResult {
        let merged = await run(executable: executable, arguments: arguments)
        return BoundedSeparatedProcessResult(termination: merged.termination, stdout: merged.output, stderr: "")
    }
}

extension BoundedProcessRunner: DiagnosticsCommandRunning {}

/// What the app already knows, read once when Diagnostics runs.
struct DiagnosticsSnapshot: Equatable {
    struct SelectedDevice: Equatable {
        let id: String
        let displayName: String
        /// The transport the helper's connection to this device uses.
        let transport: LocationTransport
        let productVersion: String?
    }

    var pythonPath: String
    var selectedDevice: SelectedDevice?
    var desiredCoordinate: LocationCoordinate?
    /// PID of the location helper this app session runs or adopted; nil when none.
    var helperProcessID: Int32?
    var tunnelState: TunnelState
    var tunnelInfo: TunnelInfo?
    /// The DVT lane of the location currently held on the device, if any.
    var heldLocationLane: String?
}

extension DiagnosticsSnapshot {
    /// Reads the live app state. Reads only: nothing is started, opened or sent.
    @MainActor
    static func live(appState: AppState) -> DiagnosticsSnapshot {
        let tunnel = TunneldManager.shared
        let selected = appState.selectedDevice.map { device in
            SelectedDevice(device: device, transport: appState.deviceManager.helperConnectTransport(for: device.id))
        }
        let coordinatorState = appState.locationSessionCoordinator.state
        let heldReceipt: LocationInjectionReceipt? = {
            if case .active(let receipt) = coordinatorState.application { return receipt }
            return coordinatorState.heldWhileApplying
        }()
        return DiagnosticsSnapshot(
            pythonPath: PythonPathResolver.path,
            selectedDevice: selected,
            desiredCoordinate: appState.locationPresentation.desiredCoordinate,
            helperProcessID: PersistentLocationBridge.shared.helperProcessIdentifierIfRunning(),
            tunnelState: tunnel.state,
            tunnelInfo: tunnel.tunnelInfo,
            heldLocationLane: heldReceipt?.actualChannel?.rawValue
        )
    }
}

@MainActor
struct SystemDiagnostics {
    /// Asks the location helper, over the connection it already holds, whether a
    /// Developer Disk Image is mounted. Must never start the helper or open a connection.
    typealias DiskImageStatusQuery = @MainActor (_ deviceID: String, _ transport: LocationTransport) async -> HelperDiskImageStatus

    nonisolated static let pythonVersionArguments = ["--version"]
    nonisolated static var capabilityProbeArguments: [String] {
        ["-c", PythonPathResolver.pymobiledevice3CapabilityProbeScript]
    }
    /// usbmuxd's device list, one run per connection type. `--simple` lists UDIDs without
    /// connecting to lockdownd (pymobiledevice3 11.49.1); the plain form opened a lockdown
    /// session on every listed phone (review 2026-11-03 issue 5).
    nonisolated static let usbmuxListUSBArguments = ["-m", "pymobiledevice3", "usbmux", "list", "--simple", "--usb"]
    nonisolated static let usbmuxListNetworkArguments = ["-m", "pymobiledevice3", "usbmux", "list", "--simple", "--network"]

    let runner: any DiagnosticsCommandRunning
    let diskImageStatus: DiskImageStatusQuery

    /// The bundled tested lock's text (P1-2b); nil when the app carries none.
    let lockText: String?

    init(
        runner: any DiagnosticsCommandRunning,
        diskImageStatus: @escaping DiskImageStatusQuery,
        lockText: String? = nil
    ) {
        self.runner = runner
        self.diskImageStatus = diskImageStatus
        self.lockText = lockText
    }

    /// The production checks: the bounded runner and the shared helper's read-only query.
    static func live() -> SystemDiagnostics {
        SystemDiagnostics(
            runner: BoundedProcessRunner(),
            diskImageStatus: { deviceID, transport in
                await PersistentLocationBridge.shared.ddiStatus(deviceId: deviceID, transport: transport)
            },
            lockText: ManagedRuntimeLock.bundledLockURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        )
    }

    /// Runs the checks in order. A cancelled run (the Diagnostics sheet closed) cancels the
    /// command in flight and starts no further check (review 2026-11-03 issue 6).
    func run(_ snapshot: DiagnosticsSnapshot) async -> [DiagnosticResult] {
        let checks: [@MainActor () async -> DiagnosticResult] = [
            { await checkPython(snapshot) },
            { await checkCapabilities(snapshot) },
            { await checkRuntimeLock(snapshot) },
            { checkHelper(snapshot) },
            { checkConnection(snapshot) },
            { await checkDiskImage(snapshot) },
            { await checkUsbmux(snapshot) },
            { checkSelectedDevice(snapshot) },
            { checkTargetLocation(snapshot) },
        ]
        var results: [DiagnosticResult] = []
        for check in checks {
            guard !Task.isCancelled else { break }
            results.append(await check())
        }
        return results
    }

    /// Shared outcome for the six-capability probe used by both Diagnostics and Onboarding.
    enum CapabilityProbeOutcome: Equatable {
        case unreadable
        case capabilitiesMissing(version: String, description: String)
        case valid(version: String)
    }

    private var hasReadableBundledLock: Bool {
        lockText.flatMap { try? ManagedRuntimeLock.parse($0) } != nil
    }

    private var missingLockRecoveryAction: String {
        "Reinstall PathChanger (the bundled tested lock is missing or unreadable)"
    }

    // MARK: - Checks

    private func checkPython(_ snapshot: DiagnosticsSnapshot) async -> DiagnosticResult {
        let name = "Python runtime"
        let result = await runner.run(executable: snapshot.pythonPath, arguments: Self.pythonVersionArguments)
        guard result.succeeded else {
            let canRebuild = hasReadableBundledLock
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "The managed Python runtime \(result.failureDescription ?? "failed").",
                recoveryAction: canRebuild
                    ? "Use PathChanger’s Install pymobiledevice3 button to rebuild the managed runtime"
                    : missingLockRecoveryAction,
                offersRuntimeRebuild: canRebuild
            )
        }
        let version = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiagnosticResult(
            name: name,
            status: .success,
            message: version.isEmpty ? "Runs" : version,
            recoveryAction: nil
        )
    }

    private func checkCapabilities(_ snapshot: DiagnosticsSnapshot) async -> DiagnosticResult {
        let name = "pymobiledevice3"
        let canRebuild = hasReadableBundledLock
        let recovery = canRebuild ? "Use PathChanger’s Install pymobiledevice3 button" : missingLockRecoveryAction
        let result = await runner.runSeparatingStreams(executable: snapshot.pythonPath, arguments: Self.capabilityProbeArguments)
        guard result.succeeded else {
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "The capability check \(result.failureDescription ?? "failed").",
                recoveryAction: recovery,
                offersRuntimeRebuild: canRebuild
            )
        }
        switch Self.evaluateCapabilityProbeOutput(result.stdout) {
        case .unreadable:
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "The capability check printed no readable report.",
                recoveryAction: recovery,
                offersRuntimeRebuild: canRebuild
            )
        case .capabilitiesMissing(_, let description):
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: description,
                recoveryAction: recovery,
                offersRuntimeRebuild: canRebuild
            )
        case .valid(let version):
            let count = PythonPathResolver.requiredPymobiledevice3Capabilities.count
            return DiagnosticResult(
                name: name,
                status: .success,
                message: "Version \(version), all \(count) required capabilities present",
                recoveryAction: nil
            )
        }
    }

    /// The read-only package inventory (P1-2b): `importlib.metadata` names and versions.
    nonisolated static let runtimeInventoryArguments = ["-c", ManagedRuntimeLock.installedDistributionsScript]

    /// P1-2b: compare the runtime with the bundled tested lock. A difference is only a
    /// warning recommending a rebuild; this check never installs, rebuilds or blocks.
    private func checkRuntimeLock(_ snapshot: DiagnosticsSnapshot) async -> DiagnosticResult {
        let name = "Tested lock"
        let rebuild = "Press Install pymobiledevice3 to rebuild the runtime from the tested lock. "
            + "Until then PathChanger keeps using the current runtime."
        guard let lockText, let lock = try? ManagedRuntimeLock.parse(lockText) else {
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "The app's tested lock is missing or unreadable, so the runtime could not be compared.",
                recoveryAction: "Reinstall PathChanger"
            )
        }
        let result = await runner.run(executable: snapshot.pythonPath, arguments: Self.runtimeInventoryArguments)
        guard result.succeeded, let installed = Self.decodeInventory(result.output) else {
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "The runtime's packages could not be listed (\(result.failureDescription ?? "unreadable output")).",
                recoveryAction: rebuild,
                offersRuntimeRebuild: true
            )
        }
        let differences = lock.differences(installed: installed)
        guard differences.isEmpty else {
            let shown = differences.prefix(6).joined(separator: "; ")
            let more = differences.count > 6 ? " and \(differences.count - 6) more" : ""
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "Rebuild recommended: the runtime differs from the tested lock: \(shown)\(more).",
                recoveryAction: rebuild,
                offersRuntimeRebuild: true
            )
        }
        return DiagnosticResult(
            name: name,
            status: .success,
            message: "Matches the tested lock (pymobiledevice3 \(lock.pinnedPymobiledevice3Version), \(installed.count) packages)",
            recoveryAction: nil
        )
    }

    /// The last output line that decodes as a name-to-version map (stderr shares the output).
    nonisolated static func decodeInventory(_ output: String) -> [String: String]? {
        for line in output.split(separator: "\n").reversed() where line.hasPrefix("{") {
            if let map = try? JSONDecoder().decode([String: String].self, from: Data(line.utf8)) { return map }
        }
        return nil
    }

    private func checkHelper(_ snapshot: DiagnosticsSnapshot) -> DiagnosticResult {
        let name = "Location helper"
        if let pid = snapshot.helperProcessID {
            return DiagnosticResult(name: name, status: .success, message: "Running (PID \(pid))", recoveryAction: nil)
        }
        return DiagnosticResult(
            name: name,
            status: .warning,
            message: "Not running in this session",
            recoveryAction: "Start Tunnel or Move starts it; Diagnostics does not"
        )
    }

    /// The helper's connection to the selected device, when it holds one.
    private func openHelperConnection(_ snapshot: DiagnosticsSnapshot) -> DiagnosticsSnapshot.SelectedDevice? {
        guard let device = snapshot.selectedDevice,
              snapshot.helperProcessID != nil,
              snapshot.tunnelState.isActive,
              let info = snapshot.tunnelInfo,
              info.channel == .helperUserspace,
              info.deviceId == device.id else {
            return nil
        }
        return device
    }

    private func checkConnection(_ snapshot: DiagnosticsSnapshot) -> DiagnosticResult {
        let name = "Device connection"
        if let device = openHelperConnection(snapshot) {
            let transport = device.transport == .usb ? "USB" : "Wi-Fi"
            let lane = snapshot.heldLocationLane.map { "lane \($0)" }
                ?? "lane reported once a location is applied"
            return DiagnosticResult(
                name: name,
                status: .success,
                message: "Open through the location helper over \(transport) (\(lane))",
                recoveryAction: nil
            )
        }
        if snapshot.tunnelState.isActive, let info = snapshot.tunnelInfo, info.exposesRSDEndpoint {
            return DiagnosticResult(
                name: name,
                status: .success,
                message: "RSD endpoint \(info.rsdAddress):\(info.rsdPort)",
                recoveryAction: nil
            )
        }
        switch snapshot.tunnelState {
        case .error(let message):
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "Connection failed: \(message)",
                recoveryAction: "Choose Start Tunnel again"
            )
        case .starting:
            return DiagnosticResult(name: name, status: .warning, message: "Opening…", recoveryAction: nil)
        case .stopping:
            return DiagnosticResult(name: name, status: .warning, message: "Closing…", recoveryAction: nil)
        case .running where snapshot.selectedDevice != nil:
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "The open connection is not for the selected device",
                recoveryAction: "Select the connected device, or Start Tunnel for this one"
            )
        case .idle, .running:
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "No device connection is open",
                recoveryAction: "Choose Start Tunnel to open it"
            )
        }
    }

    private func checkDiskImage(_ snapshot: DiagnosticsSnapshot) async -> DiagnosticResult {
        let name = "Developer Disk Image"
        guard let device = openHelperConnection(snapshot) else {
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "Not checked: it is asked over an open device connection, and none is open",
                recoveryAction: nil
            )
        }
        switch await diskImageStatus(device.id, device.transport) {
        case .mounted:
            return DiagnosticResult(name: name, status: .success, message: "Mounted", recoveryAction: nil)
        case .notMounted:
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "Not mounted. A location change does not apply until it is mounted",
                recoveryAction: "PathChanger mounts it before the next location change; keep the phone unlocked"
            )
        case .unavailable(let detail):
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "Could not check: \(LogRedaction.redactingDeviceIdentifiers(detail))",
                recoveryAction: nil
            )
        }
    }

    private func checkUsbmux(_ snapshot: DiagnosticsSnapshot) async -> DiagnosticResult {
        let name = "usbmux"
        var listed: [String: Set<String>] = [:]
        for (arguments, label) in [(Self.usbmuxListUSBArguments, "USB"), (Self.usbmuxListNetworkArguments, "Network")] {
            let result = await runner.runSeparatingStreams(executable: snapshot.pythonPath, arguments: arguments)
            guard result.succeeded else {
                return DiagnosticResult(
                    name: name,
                    status: .failure,
                    message: "Asking usbmuxd for its \(label) device list \(result.failureDescription ?? "failed").",
                    recoveryAction: nil
                )
            }
            guard let identifiers = Self.usbmuxIdentifiers(result.stdout) else {
                return DiagnosticResult(
                    name: name,
                    status: .warning,
                    message: "The \(label) device list could not be read",
                    recoveryAction: nil
                )
            }
            for id in identifiers { listed[id, default: []].insert(label) }
        }
        if let id = snapshot.selectedDevice?.id, let types = listed[id], !types.isEmpty {
            return DiagnosticResult(
                name: name,
                status: .success,
                message: "Lists the selected phone over \(types.sorted().joined(separator: " and "))",
                recoveryAction: nil
            )
        }
        let wifiNote = "Over Wi-Fi the location helper can still reach the phone through remote pairing."
        if listed.isEmpty {
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "usbmuxd lists no device. \(wifiNote)",
                recoveryAction: nil
            )
        }
        return DiagnosticResult(
            name: name,
            status: .warning,
            message: "usbmuxd lists \(listed.count) device(s), not the selected phone. \(wifiNote)",
            recoveryAction: nil
        )
    }

    private func checkSelectedDevice(_ snapshot: DiagnosticsSnapshot) -> DiagnosticResult {
        let name = "Device Selected"
        guard let device = snapshot.selectedDevice else {
            return DiagnosticResult(
                name: name,
                status: .failure,
                message: "No device selected",
                recoveryAction: "Select a device from the sidebar"
            )
        }
        let version = device.productVersion.map { " (iOS \($0))" } ?? ""
        return DiagnosticResult(name: name, status: .success, message: "\(device.displayName)\(version)", recoveryAction: nil)
    }

    private func checkTargetLocation(_ snapshot: DiagnosticsSnapshot) -> DiagnosticResult {
        let name = "Target Location"
        guard let coordinate = snapshot.desiredCoordinate else {
            return DiagnosticResult(
                name: name,
                status: .warning,
                message: "No target location set",
                recoveryAction: "Search for a location or click on the map"
            )
        }
        return DiagnosticResult(
            name: name,
            status: .success,
            message: String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude),
            recoveryAction: nil
        )
    }

    // MARK: - Parsing

    nonisolated static func decodeCapabilityReport(_ output: String) -> PythonPathResolver.Pymobiledevice3CapabilityReport? {
        // The report is the last JSON line; a warning may precede it.
        for line in output.split(separator: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"),
                  let report = try? JSONDecoder().decode(
                    PythonPathResolver.Pymobiledevice3CapabilityReport.self,
                    from: Data(trimmed.utf8)
                  ) else { continue }
            return report
        }
        return nil
    }

    /// Shared decoder + validator for the six-capability probe so Diagnostics and Onboarding
    /// interpret probe stdout identically (PR #18 review).
    nonisolated static func evaluateCapabilityProbeOutput(_ output: String) -> CapabilityProbeOutcome {
        guard let report = decodeCapabilityReport(output) else { return .unreadable }
        do {
            try PythonPathResolver.validatePymobiledevice3Capabilities(
                version: report.version,
                available: Set(report.capabilities)
            )
            return .valid(version: report.version)
        } catch {
            return .capabilitiesMissing(version: report.version, description: error.localizedDescription)
        }
    }

    /// The device identifiers in `usbmux list --simple` stdout (a JSON array of strings).
    /// Scans flat JSON string arrays starting independently at each `[`, so prior unpaired
    /// quotes cannot mask the device list and nested non-string arrays are rejected before
    /// copying or decoding (strictly O(n) time and bytes copied). Prefers the last valid
    /// JSON string array so leading warning arrays never mask the real device list.
    nonisolated static func usbmuxIdentifiers(_ output: String) -> [String]? {
        let bytes = Array(output.utf8)
        let decoder = JSONDecoder()
        var lastMatch: [String]?
        var idx = 0

        while idx < bytes.count {
            if bytes[idx] == 0x5B, // '['
               let end = scanJSONStringArray(in: bytes, from: idx),
               let items = try? decoder.decode([String].self, from: Data(bytes[idx...end])) {
                lastMatch = items
                idx = end + 1
                continue
            }
            idx += 1
        }
        return lastMatch
    }

    /// Recognizes the exact byte span of a flat JSON array of strings starting at `start`
    /// (`bytes[start] == '['`) without copying. Rejects nested `[` and non-string items
    /// immediately; returns the closing `']'` index on match, or `nil` otherwise.
    private nonisolated static func scanJSONStringArray(in bytes: [UInt8], from start: Int) -> Int? {
        let count = bytes.count
        var pos = skipJSONWhitespace(in: bytes, from: start + 1)
        guard pos < count else { return nil }
        if bytes[pos] == 0x5D { return pos } // ']'

        while pos < count {
            guard let afterString = scanJSONString(in: bytes, from: pos) else { return nil }
            pos = skipJSONWhitespace(in: bytes, from: afterString)
            guard pos < count else { return nil }
            if bytes[pos] == 0x5D { return pos } // ']'
            guard bytes[pos] == 0x2C else { return nil } // ','
            pos = skipJSONWhitespace(in: bytes, from: pos + 1)
        }
        return nil
    }

    /// Scans one JSON string literal starting at `bytes[start] == '"'` and returns the index
    /// immediately after its closing `'"'`, or `nil` if unclosed or containing raw controls.
    private nonisolated static func scanJSONString(in bytes: [UInt8], from start: Int) -> Int? {
        let count = bytes.count
        guard start < count, bytes[start] == 0x22 else { return nil } // '"'
        var pos = start + 1
        while pos < count {
            let byte = bytes[pos]
            if byte == 0x5C { // '\'
                guard pos + 1 < count, bytes[pos + 1] >= 0x20 else { return nil }
                pos += 2
            } else if byte == 0x22 { // '"'
                return pos + 1
            } else if byte < 0x20 { // unescaped control character invalid in JSON string
                return nil
            } else {
                pos += 1
            }
        }
        return nil
    }

    private nonisolated static func skipJSONWhitespace(in bytes: [UInt8], from start: Int) -> Int {
        var pos = start
        while pos < bytes.count {
            let byte = bytes[pos]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                pos += 1
            } else {
                break
            }
        }
        return pos
    }
}

extension DiagnosticsSnapshot.SelectedDevice {
    /// The selected phone as Diagnostics names it: its plain name; the check appends the version once.
    init(device: Device, transport: LocationTransport) {
        self.init(id: device.id, displayName: device.chromeTitle, transport: transport, productVersion: device.productVersion)
    }
}
