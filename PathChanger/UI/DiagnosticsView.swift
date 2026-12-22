//
//  DiagnosticsView.swift
//  PathChanger
//
//  Comprehensive system diagnostics to identify setup issues
//

import SwiftUI
import AppKit

/// Diagnostic result for each check
struct DiagnosticResult: Identifiable {
    let id = UUID()
    let name: String
    let status: Status
    let message: String
    let recoveryAction: String?
    /// AUDIT-17: true when recoveryAction instructs pressing "Install pymobiledevice3".
    let offersRuntimeRebuild: Bool

    init(
        name: String,
        status: Status,
        message: String,
        recoveryAction: String?,
        offersRuntimeRebuild: Bool = false
    ) {
        self.name = name
        self.status = status
        self.message = message
        self.recoveryAction = recoveryAction
        self.offersRuntimeRebuild = offersRuntimeRebuild
    }

    enum Status {
        case success, warning, failure, checking

        var icon: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .failure: return "xmark.circle.fill"
            case .checking: return "circle.dotted"
            }
        }

        var color: Color {
            switch self {
            case .success: return Organic.statusGreen
            case .warning: return Organic.statusOrange
            case .failure: return Organic.statusRed
            case .checking: return .gray
            }
        }
    }
}

/// The tunnel endpoint the removed Settings window listed, as read-only localized lines
/// (UX-4b). The port is written without digit grouping so it reads as the real number.
struct TunnelEndpointLines: Equatable {
    let address: String
    let port: String
    let interface: String?

    init?(_ info: TunnelInfo?) {
        guard let info, info.exposesRSDEndpoint else { return nil }
        address = String(format: L10n.Diagnostics.tunnelAddress, info.rsdAddress)
        port = String(format: L10n.Diagnostics.tunnelPort, String(info.rsdPort))
        interface = info.interface.map { String(format: L10n.Diagnostics.tunnelInterface, $0) }
    }
}

/// Pure policy for offering and guarding the Diagnostics runtime-rebuild action (AUDIT-17).
enum DiagnosticsRebuildPolicy {
    static func isRebuildAvailable(results: [DiagnosticResult]) -> Bool {
        results.contains(where: \.offersRuntimeRebuild)
    }

    static func disabledReason(isRebuilding: Bool, sessionActive: Bool) -> String? {
        if isRebuilding {
            return "Rebuilding the managed runtime…"
        }
        if sessionActive {
            return "Stop the active tunnel or location session before rebuilding the managed runtime."
        }
        return nil
    }
}

/// Runs the staged managed-runtime rebuild from Diagnostics via shared `@MainActor`
/// state so progress, errors, and single-flight re-entrancy survive sheet lifecycles,
/// without flipping the main window into the blocking repair screen if an optional
/// lock-drift rebuild fails (PR #18 review).
@MainActor
final class DiagnosticsRuntimeRebuilder: ObservableObject {
    static let shared = DiagnosticsRuntimeRebuilder()

    struct Outcome: Equatable {
        let succeeded: Bool
        let errorMessage: String?
    }

    @Published private(set) var isRebuilding = false
    @Published private(set) var progressMessage = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var completedRebuildCount = 0

    init() {}

    @discardableResult
    func rebuild(
        validator: DependencyValidator,
        performRebuild: (@MainActor (@escaping @MainActor (String) -> Void) async throws -> String)? = nil
    ) async -> Outcome? {
        guard !isRebuilding, validator.validationStatus != .installing else { return nil }
        isRebuilding = true
        errorMessage = nil
        progressMessage = "Preparing the managed location runtime…"
        defer { isRebuilding = false }

        do {
            let output: String
            if let performRebuild {
                output = try await performRebuild { [weak self] message in
                    self?.progressMessage = message
                }
            } else {
                let bootstrapPython = try DependencyValidator.selectBootstrapPython(
                    PythonPathResolver.bootstrapPythonCandidates,
                    isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
                )
                output = try await DependencyValidator.stagedManagedRuntimeRebuild(
                    managedPythonPath: PythonPathResolver.managedPythonPath,
                    bootstrapPython: bootstrapPython,
                    lockURL: ManagedRuntimeLock.bundledLockURL,
                    runCommand: { executable, arguments, timeout in
                        await BoundedProcessRunner(timeout: timeout).runSeparatingStreams(
                            executable: executable,
                            arguments: arguments
                        )
                    },
                    progress: { [weak self] message in
                        Task { @MainActor [weak self] in
                            self?.progressMessage = message
                        }
                    }
                )
            }
            Logger.info("Diagnostics managed runtime rebuild finished:\n\(output.suffix(500))", category: .device)
            progressMessage = "Install finished. Rechecking…"
            await validator.validateAll()
            progressMessage = ""
            completedRebuildCount += 1
            return Outcome(succeeded: true, errorMessage: nil)
        } catch {
            Logger.error("Diagnostics managed runtime rebuild failed: \(error.localizedDescription)", category: .device)
            // Re-validate the existing live runtime: if staging rolled back and the existing
            // runtime still works, validateAll() keeps showsRepairView == false instead of
            // locking the user out of the main UI.
            await validator.validateAll()
            let failureMessage = "Install failed: \(error.localizedDescription)"
            errorMessage = failureMessage
            completedRebuildCount += 1
            return Outcome(succeeded: false, errorMessage: failureMessage)
        }
    }
}

/// Diagnostics view for troubleshooting
struct DiagnosticsView: View {
    @EnvironmentObject var appState: AppState
    /// The one tunnel owner; read only, for the endpoint lines and active-session guard.
    @ObservedObject var tunnel: TunneldManager = .shared
    @ObservedObject var dependencyValidator: DependencyValidator = .shared
    @ObservedObject var rebuilder: DiagnosticsRuntimeRebuilder = .shared

    @State private var results: [DiagnosticResult] = []
    @State private var isRunning = false
    /// Bumped by Run Diagnostics; the run is the `.task(id:)` for it, which SwiftUI
    /// cancels when the sheet closes (review 2026-11-03 issue 6).
    @State private var diagnosticsRun = 0
    @State private var isExportingLogs = false
    @State private var exportedLogURL: URL?
    @State private var showExportSuccess = false

    private var isAnyInstallActive: Bool {
        rebuilder.isRebuilding || dependencyValidator.validationStatus == .installing
    }

    private var isSessionActiveForRebuild: Bool {
        tunnel.state.isActive
            || tunnel.isStarting
            || tunnel.isWaitingForDevice
            || tunnel.state == .stopping
            || appState.isTunnelAutoReconnecting
            || appState.requiresLocationQuitDecision
    }

    private var rebuildDisabledReason: String? {
        DiagnosticsRebuildPolicy.disabledReason(
            isRebuilding: isAnyInstallActive,
            sessionActive: isSessionActiveForRebuild
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                Image(systemName: "stethoscope")
                    .font(.title2)
                Text("System Diagnostics")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                Button {
                    Task { await exportDiagnosticLogs() }
                } label: {
                    Label(isExportingLogs ? "Exporting..." : "Export Logs", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(isExportingLogs)

                Button {
                    // `.task(id:)` below runs it, so closing the sheet cancels the run.
                    diagnosticsRun += 1
                } label: {
                    Label(isRunning ? "Running..." : "Run Diagnostics", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunning || isAnyInstallActive)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Location session")
                    .font(.headline)
                Text(appState.locationPresentation.sessionDiagnostic)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("location.diagnostics.session")
                Text(appState.locationPresentation.deviceLifecycleLabel + " · " + appState.locationPresentation.connectionLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let endpoint = TunnelEndpointLines(tunnel.tunnelInfo) {
                    tunnelEndpointLines(endpoint)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // Results
            if results.isEmpty && !isRunning {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("Click 'Run Diagnostics' to check your setup")
                        .foregroundColor(.secondary)
                    Text("Diagnostics only reads. It never changes the phone's location or the connection.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ProgressView("Running read-only checks…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if DiagnosticsRebuildPolicy.isRebuildAvailable(results: results) {
                            runtimeRebuildActionBanner
                        }
                        ForEach(results) { result in
                            DiagnosticResultRow(result: result)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }

            // Summary
            if !results.isEmpty {
                Divider()

                let failures = results.filter { $0.status == .failure }.count
                let warnings = results.filter { $0.status == .warning }.count

                HStack {
                    if failures > 0 {
                        Label("\(failures) issues found", systemImage: "xmark.circle.fill")
                            .foregroundColor(Organic.statusRed)
                    } else if warnings > 0 {
                        Label("\(warnings) warnings", systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(Organic.statusOrange)
                    } else {
                        Label("All checks passed!", systemImage: "checkmark.circle.fill")
                            .foregroundColor(Organic.statusGreen)
                    }

                    Spacer()

                    if failures > 0 {
                        Text("Fix the issues above to enable location spoofing")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: 500, minHeight: 400)
        .task(id: diagnosticsRun) {
            guard diagnosticsRun > 0 else { return }
            await runDiagnostics()
        }
        .onChange(of: rebuilder.completedRebuildCount) { _, _ in
            diagnosticsRun += 1
        }
        .alert("Logs Exported", isPresented: $showExportSuccess) {
            Button("Show in Finder") {
                if let url = exportedLogURL {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Button("OK", role: .cancel) { }
        } message: {
            if let url = exportedLogURL {
                Text("Logs exported to:\n\(url.path)")
            }
        }
    }

    @MainActor
    private func tunnelEndpointLines(_ endpoint: TunnelEndpointLines) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.Diagnostics.tunnelEndpoint)
                .font(.subheadline.weight(.semibold))
            Text(endpoint.address)
            Text(endpoint.port)
            if let interface = endpoint.interface {
                Text(interface)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics.tunnelEndpoint")
    }

    func exportDiagnosticLogs() async {
        isExportingLogs = true

        // Log the last diagnostic outcome (check names and statuses only) before export
        let summary = results.map { "\($0.name): \($0.status)" }.joined(separator: ", ")
        Logger.info("Exporting diagnostic logs - last diagnostics: \(summary.isEmpty ? "not run" : summary)", category: .general)

        if let url = await Logger.exportLogs() {
            exportedLogURL = url
            showExportSuccess = true
            Logger.info("Diagnostic logs exported successfully to: \(url.path)", category: .general)
        } else {
            // Show error if export failed
            Logger.error("Failed to export diagnostic logs", category: .general)
        }

        isExportingLogs = false
    }

    /// Read-only: see `SystemDiagnostics`. Nothing here sends a location or starts or
    /// stops a tunnel or the location helper. Cancelled with its `.task` (sheet closed):
    /// the command in flight is stopped and no partial results are shown.
    @MainActor
    func runDiagnostics() async {
        isRunning = true
        defer { isRunning = false }
        results = []
        let snapshot = DiagnosticsSnapshot.live(appState: appState)
        let finished = await SystemDiagnostics.live().run(snapshot)
        guard !Task.isCancelled else { return }
        results = finished
    }
    @MainActor
    private var runtimeRebuildActionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    Task { await rebuildRuntimeFromTestedLock() }
                } label: {
                    if isAnyInstallActive {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Installing…")
                        }
                    } else {
                        Label("Install pymobiledevice3", systemImage: "arrow.down.app")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(rebuildDisabledReason != nil)
                .help(rebuildDisabledReason ?? "Rebuild the managed Python 3.13 runtime from the bundled tested lock")
                .accessibilityIdentifier("diagnostics.installPymobiledevice3")

                let activeProgress = rebuilder.progressMessage.isEmpty ? dependencyValidator.installProgress : rebuilder.progressMessage
                if isAnyInstallActive, !activeProgress.isEmpty {
                    Text(activeProgress)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                } else if let reason = rebuildDisabledReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if let errorMessage = rebuilder.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(Organic.statusRed)
                    .accessibilityIdentifier("diagnostics.rebuildError")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// AUDIT-17: explicit user-triggered rebuild from the bundled tested lock.
    /// Diagnostics itself remains read-only until the user presses this button, and the
    /// action stays disabled while any tunnel or location session is active.
    @MainActor
    func rebuildRuntimeFromTestedLock() async {
        guard rebuildDisabledReason == nil else { return }
        _ = await rebuilder.rebuild(validator: dependencyValidator)
    }
}

struct DiagnosticResultRow: View {
    let result: DiagnosticResult

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: result.status.icon)
                .foregroundColor(result.status.color)
                .font(.title3)

            VStack(alignment: .leading, spacing: 4) {
                Text(result.name)
                    .fontWeight(.medium)

                Text(result.message)
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let recovery = result.recoveryAction {
                    Text(recovery)
                        .font(.caption)
                        .foregroundColor(Organic.statusBlue)
                        .padding(.top, 2)
                }
            }

            Spacer()
        }
        .padding(12)
        .background(Color(.controlBackgroundColor))
        .cornerRadius(8)
    }
}

/// Wrapper for presenting DiagnosticsView as a dismissible sheet
struct DiagnosticsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState
    @ObservedObject var rebuilder: DiagnosticsRuntimeRebuilder = .shared
    @ObservedObject var dependencyValidator: DependencyValidator = .shared

    private var isAnyInstallActive: Bool {
        rebuilder.isRebuilding || dependencyValidator.validationStatus == .installing
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with close button
            HStack {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape)
                .disabled(isAnyInstallActive)
                .help(
                    isAnyInstallActive
                        ? "Wait for the managed runtime rebuild to finish before closing Diagnostics"
                        : L10n.Accessibility.closeDiagnostics
                )
                .accessibilityLabel(L10n.Accessibility.closeDiagnostics)
            }
            .padding(.horizontal)
            .padding(.top, 12)

            DiagnosticsView()
                .environmentObject(appState)
        }
        .frame(minWidth: 600, minHeight: 500)
        .interactiveDismissDisabled(isAnyInstallActive)
    }
}

#if DEBUG
struct DiagnosticsView_Previews: PreviewProvider {
    static var previews: some View {
        DiagnosticsView()
            .environmentObject(AppState())
    }
}
#endif
