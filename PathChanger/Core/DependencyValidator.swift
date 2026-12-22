//
//  DependencyValidator.swift
//  PathChanger
//
//  Pre-flight validation of Python and pymobiledevice3 dependencies
//  Prevents startup failures by validating all required tools upfront
//

import Foundation
import Darwin

/// Validates project dependencies at startup
@MainActor
class DependencyValidator: ObservableObject {
    @Published var validationStatus: ValidationStatus = .pending
    @Published var errors: [ValidationError] = []
    @Published var installProgress: String = ""
    /// AUD2-4: the one owner of the window's repair-vs-main choice. On when a check fails, kept
    /// through `.installing` and the install's recheck, off only when a check passes.
    @Published private(set) var showsRepairView = false
    /// True for the whole install or rebuild (stage, promote, recheck): no dependency check,
    /// tunnel or location session starts from a runtime being replaced (PR 18 review).
    @Published private(set) var isChangingRuntime = false
    /// Where the running change reports its progress besides `installProgress`.
    private var progressObserver: (@MainActor (String) -> Void)?
    private let checkOverride: (() async -> [ValidationError])?
    private let rebuildOverride: (() async throws -> String)?
    /// The check running now: a second caller shares it, and a runtime change waits for it so
    /// its result cannot land on the change's (PR 24 review round 2).
    private var validationInFlight: Task<Void, Never>?
    /// Operations holding the runtime (`ManagedRuntimeChangeGate.holdingRuntime`): a change waits
    /// for them before it stages anything (PR 24 review round 3).
    private var runtimeHolds = 0
    private var runtimeHoldWaiters: [CheckedContinuation<Void, Never>] = []

    enum ValidationStatus {
        case pending
        case validating
        case valid
        case invalid
        case installing
    }

    struct ValidationError: Identifiable {
        let id = UUID()
        let type: ErrorType
        let message: String
        let suggestion: String

        enum ErrorType {
            case pythonMissing
            case pythonVersionTooOld
            case pymobiledevice3Missing
            case pymobiledevice3CapabilitiesMissing
            case pythonNotExecutable
        }
    }

    static let shared = DependencyValidator()
    private init() { checkOverride = nil; rebuildOverride = nil }

    /// Tests: a validator whose checks and runtime rebuild the test controls.
    init(check: @escaping () async -> [ValidationError], rebuild: @escaping () async throws -> String) {
        checkOverride = check
        rebuildOverride = rebuild
    }

    private func runValidation() async {
        validationStatus = .validating
        errors.removeAll()
        if let checkOverride {
            errors = await checkOverride()
        } else {
            _ = PythonPathResolver.refresh()
            // Validate Python first
            await validatePython()
            // Only if Python is valid, check pymobiledevice3
            if !errors.contains(where: { $0.type == .pythonMissing || $0.type == .pythonVersionTooOld }) {
                await validatePymobiledevice3()
            }
        }

        // Update status
        validationStatus = errors.isEmpty ? .valid : .invalid
        showsRepairView = !errors.isEmpty

        // Log results
        if errors.isEmpty {
            Logger.info("✅ All dependencies validated successfully", category: .device)
        } else {
            Logger.error("❌ Dependency validation failed: \(errors.count) issue(s) found", category: .device)
            for error in errors {
                Logger.error("  - \(error.message)", category: .device)
            }
        }
    }

    /// Validate Python installation
    private func validatePython() async {
        do {
            try await PythonPathResolver.validateInstallation()
            Logger.info("✅ Python validation passed", category: .device)
        } catch let error as PythonResolverError {
            let validationError = Self.mapPythonError(error)
            errors.append(validationError)
            Logger.error("❌ Python validation failed: \(validationError.message)", category: .device)
        } catch {
            errors.append(ValidationError(
                type: .pythonMissing,
                message: "Unknown Python error: \(error.localizedDescription)",
                suggestion: "Check Python installation and try again"
            ))
        }
    }

    /// Validate pymobiledevice3 installation
    private func validatePymobiledevice3() async {
        do {
            try await PythonPathResolver.validatePymobiledevice3()
            Logger.info("✅ pymobiledevice3 validation passed", category: .device)
        } catch let error as PythonResolverError {
            let validationError = Self.mapPmd3Error(error)
            errors.append(validationError)
            Logger.error("❌ pymobiledevice3 validation failed: \(validationError.message)", category: .device)
        } catch {
            errors.append(ValidationError(
                type: .pymobiledevice3Missing,
                message: "Unknown pymobiledevice3 error: \(error.localizedDescription)",
                suggestion: "Check pymobiledevice3 installation and try again"
            ))
        }
    }

    /// Map PythonResolverError to ValidationError for Python
    nonisolated static func mapPythonError(_ error: PythonResolverError) -> ValidationError {
        switch error {
        case .pythonNotFound:
            return ValidationError(
                type: .pythonMissing,
                message: "Python \(PythonPathResolver.requiredPythonVersion.major).\(PythonPathResolver.requiredPythonVersion.minor) is not installed",
                suggestion: PythonPathResolver.python313InstallInstruction
            )
        case .pythonNotExecutable(let path):
            return ValidationError(
                type: .pythonNotExecutable,
                message: "Python at '\(path)' is not executable",
                suggestion: "Check file permissions or reinstall Python"
            )
        case .invalidPythonVersion(let version):
            return ValidationError(
                type: .pythonVersionTooOld,
                message: "Python version \(version) is not supported; the managed runtime requires Python \(PythonPathResolver.requiredPythonVersion.major).\(PythonPathResolver.requiredPythonVersion.minor)",
                suggestion: PythonPathResolver.python313InstallInstruction
            )
        case .pymobiledevice3NotInstalled:
            return ValidationError(
                type: .pythonMissing,
                message: "Unexpected error during Python validation",
                suggestion: "Try restarting the application"
            )
        case .pymobiledevice3CapabilitiesMissing:
            return ValidationError(
                type: .pythonVersionTooOld,
                message: "Unexpected error during Python validation",
                suggestion: "Try restarting the application"
            )
        }
    }

    /// Map PythonResolverError to ValidationError for pymobiledevice3
    nonisolated static func mapPmd3Error(_ error: PythonResolverError) -> ValidationError {
        switch error {
        case .pymobiledevice3NotInstalled:
            return ValidationError(
                type: .pymobiledevice3Missing,
                message: "The managed pymobiledevice3 runtime is not installed",
                suggestion: "Build the managed runtime from PathChanger's reviewed dependency snapshot"
            )
        case .pymobiledevice3CapabilitiesMissing(let version, let missing):
            return ValidationError(
                type: .pymobiledevice3CapabilitiesMissing,
                message: "pymobiledevice3 \(version) is missing required capabilities: \(missing.joined(separator: ", "))",
                suggestion: "Install a reviewed pymobiledevice3 snapshot that provides every required capability"
            )
        case .pythonNotFound, .pythonNotExecutable, .invalidPythonVersion:
            return ValidationError(
                type: .pymobiledevice3Missing,
                message: "Cannot validate the managed location runtime",
                suggestion: PythonPathResolver.python313InstallInstruction
            )
        }
    }

    /// Check if validation was successful
    var isValid: Bool {
        validationStatus == .valid
    }

    /// Get the first error message for display
    var firstErrorMessage: String? {
        errors.first?.message
    }

    /// Get recovery suggestion for first error
    var firstErrorSuggestion: String? {
        errors.first?.suggestion
    }

    /// True when the deterministic managed runtime is missing, corrupt, or has a dependency mismatch.
    var canInstallPymobiledevice3: Bool {
        let pythonBroken = errors.contains {
            $0.type == .pythonMissing || $0.type == .pythonVersionTooOld || $0.type == .pythonNotExecutable
        }
        let pmd3Issue = errors.contains {
            $0.type == .pymobiledevice3Missing || $0.type == .pymobiledevice3CapabilitiesMissing
        }
        return pythonBroken || pmd3Issue
    }

    /// Rebuild the managed runtime from the bundled hashed lock (P1-2, owner 2026-11-30:
    /// the tested pymobiledevice3 pin and every transitive dependency, pyenv-first
    /// Python 3.13 bootstrap). Staging refuses any runtime that differs from the lock.
    func installLatestPymobiledevice3() async {
        _ = await changeRuntime(recheckingAfterFailure: false, onProgress: nil)
    }

    /// What a rebuild ended with: whether the rebuilt runtime passed its recheck, and the last progress text.
    struct RuntimeRebuildOutcome: Equatable {
        let succeeded: Bool
        let message: String
    }

    /// The Diagnostics rebuild (PR 18 review): the same single change as Install, so
    /// `validateAll()` and every new tunnel or location session wait until it ends. Staging
    /// never promotes a runtime that failed, so after a failure the live runtime is rechecked
    /// as it is rather than the repair view forced. Nil when a change is already running.
    func rebuildRuntimeFromTestedLock(onProgress: (@MainActor (String) -> Void)? = nil) async -> RuntimeRebuildOutcome? {
        await changeRuntime(recheckingAfterFailure: true, onProgress: onProgress)
    }

    private func changeRuntime(
        recheckingAfterFailure: Bool,
        onProgress: (@MainActor (String) -> Void)?
    ) async -> RuntimeRebuildOutcome? {
        guard !isChangingRuntime else { return nil }
        isChangingRuntime = true
        progressObserver = onProgress
        defer {
            isChangingRuntime = false
            progressObserver = nil
        }
        // A check that began before this change finishes before anything is staged or promoted.
        await validationInFlight?.value
        // A foreign helper's replacement that stopped the orphan launches its successor first.
        await waitForRuntimeHolds()
        validationStatus = .installing
        reportProgress("Preparing the managed location runtime…")

        do {
            let output: String
            if let rebuildOverride { output = try await rebuildOverride() } else { output = try await rebuildManagedRuntime() }
            Logger.info("Managed location runtime install finished:\n\(output.suffix(500))", category: .device)
            reportProgress("Install finished. Rechecking…")
            await runValidation()
            let ready = validationStatus == .valid
            reportProgress(ready ? "Managed location runtime is ready." : "Install completed but validation did not pass.")
            return RuntimeRebuildOutcome(succeeded: ready, message: installProgress)
        } catch {
            Logger.error("Managed location runtime install failed: \(error.localizedDescription)", category: .device)
            if recheckingAfterFailure {
                await runValidation()
            } else {
                validationStatus = .invalid
                showsRepairView = true
            }
            reportProgress("Install failed: \(error.localizedDescription)")
            return RuntimeRebuildOutcome(succeeded: false, message: installProgress)
        }
    }

    private func reportProgress(_ message: String) {
        installProgress = message
        progressObserver?(message)
    }

    /// The first executable bootstrap candidate (newest pyenv 3.13.x, then Homebrew
    /// python@3.13); with none, an error that says exactly what to install.
    nonisolated static func selectBootstrapPython(
        _ candidates: [String],
        isExecutable: (String) -> Bool
    ) throws -> String {
        guard let python = candidates.first(where: isExecutable) else {
            throw installerError(
                "No Python 3.13 was found (pyenv or Homebrew). \(PythonPathResolver.python313InstallInstruction)"
            )
        }
        return python
    }

    private func rebuildManagedRuntime() async throws -> String {
        let bootstrapPython = try Self.selectBootstrapPython(
            PythonPathResolver.bootstrapPythonCandidates,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )

        return try await Self.stagedManagedRuntimeRebuild(
            managedPythonPath: PythonPathResolver.managedPythonPath,
            bootstrapPython: bootstrapPython,
            lockURL: ManagedRuntimeLock.bundledLockURL,
            runCommand: { executable, arguments, timeout in
                await self.runInstallerCommand(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout
                )
            },
            progress: { [weak self] message in
                self?.reportProgress(message)
            }
        )
    }

    /// The staged rebuild itself (F-07): build the replacement runtime under a
    /// `location.staging-<uuid>` sibling, run the six-capability probe against the
    /// STAGING python, and only then swap it over the live runtime — preserving the
    /// previous runtime at `location.rollback`.
    ///
    /// Every command runs through the injected bounded runner (production:
    /// `BoundedProcessRunner` via `runInstallerCommand`): one deadline per step with
    /// SIGTERM→SIGKILL escalation, concurrent stdout/stderr drain under a 1 MB cap —
    /// no temp log file, no unbounded `Data(contentsOf:)`, no SIGTERM-only hang.
    ///
    /// Static + fully injected so tests drive the whole sequence under a temporary
    /// runtime root with a scripted runner — no venv, no pip, no network.
    static func stagedManagedRuntimeRebuild(
        managedPythonPath: String,
        bootstrapPython: String,
        lockURL: URL?,
        runCommand: (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult,
        progress: (String) -> Void
    ) async throws -> String {
        let fileManager = FileManager.default
        let managedPython = URL(fileURLWithPath: managedPythonPath).standardizedFileURL
        let finalRuntime = managedPython.deletingLastPathComponent().deletingLastPathComponent()
        let runtimeParent = finalRuntime.deletingLastPathComponent()
        let stagingRuntime = runtimeParent.appendingPathComponent("location.staging-\(UUID().uuidString)")
        let stagingPython = stagingRuntime.appendingPathComponent("bin/python3")
        let rollbackRuntime = runtimeParent.appendingPathComponent("location.rollback")

        // P1-2: read and check the hashed lock before anything runs.
        let (lock, lockURL) = try loadInstallerLock(lockURL)

        try fileManager.createDirectory(at: runtimeParent, withIntermediateDirectories: true)
        let installLock = runtimeParent.appendingPathComponent(".location-install.lock")
        let lockDescriptor = open(
            installLock.path,
            O_CREAT | O_RDWR | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard lockDescriptor >= 0 else {
            throw installerError("Unable to open the managed runtime installation lock")
        }
        guard flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(lockDescriptor)
            throw installerError("Another managed runtime installation is already in progress")
        }
        defer {
            flock(lockDescriptor, LOCK_UN)
            close(lockDescriptor)
            try? fileManager.removeItem(at: stagingRuntime)
        }

        func rejectSymbolicLink(_ url: URL) throws {
            if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw installerError("Refusing a symbolic-link runtime path: \(url.lastPathComponent)")
            }
        }
        try [finalRuntime, rollbackRuntime, stagingRuntime].forEach(rejectSymbolicLink)

        // Orphaned staging trees survive a SIGKILLed install (the defer above only
        // runs on a live exit). Sweep them under the lock; the live runtime is
        // never touched here.
        if let siblings = try? fileManager.contentsOfDirectory(atPath: runtimeParent.path) {
            for name in siblings where name.hasPrefix("location.staging-") {
                try? fileManager.removeItem(at: runtimeParent.appendingPathComponent(name))
            }
        }

        progress("Creating an isolated Python 3.13 runtime…")
        var output = try requireInstallerSuccess(
            await runCommand(bootstrapPython, ["-m", "venv", stagingRuntime.path], 120),
            label: "venv creation"
        )

        let installArguments = PythonPathResolver.pymobiledevice3InstallArguments(
            for: stagingPython.path,
            lockPath: lockURL.path,
            managedPythonPath: managedPythonPath
        )
        guard !installArguments.isEmpty else {
            throw installerError("Refusing to install outside the managed staging runtime")
        }
        progress("Installing the tested location dependencies…")
        output += try requireInstallerSuccess(
            await runCommand(stagingPython.path, installArguments, 600),
            label: "pymobiledevice3 install"
        )

        // The six-capability probe runs against the STAGING python BEFORE promotion
        // (F-07): a runtime that cannot provide every capability PathChanger uses —
        // or whose version sits below the diagnostic floor — never replaces the
        // live one. The report's JSON comes from stdout only.
        progress("Verifying the runtime capability floor…")
        let probeResult = await runCommand(
            stagingPython.path,
            ["-c", PythonPathResolver.pymobiledevice3CapabilityProbeScript],
            30
        )
        _ = try requireInstallerSuccess(probeResult, label: "capability probe")
        guard let probeData = probeResult.stdout.data(using: .utf8),
              let report = try? JSONDecoder().decode(
                  PythonPathResolver.Pymobiledevice3CapabilityReport.self,
                  from: probeData
              ) else {
            throw installerError("The staged runtime's capability probe returned unreadable output")
        }
        guard PythonPathResolver.isPymobiledevice3VersionAtLeastFloor(report.version) else {
            throw installerError(
                "pymobiledevice3 \(report.version) is below the diagnostic floor \(ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion)"
            )
        }
        do {
            try PythonPathResolver.validatePymobiledevice3Capabilities(
                version: report.version,
                available: Set(report.capabilities)
            )
        } catch {
            throw installerError("Staged runtime failed the capability probe: \(error.localizedDescription)")
        }
        progress("Checking the runtime against the tested lock…")
        try await verifyStagedRuntimeMatchesLock(
            lock,
            probedVersion: report.version,
            stagingPython: stagingPython.path,
            runCommand: runCommand
        )

        try [finalRuntime, rollbackRuntime, stagingRuntime].forEach(rejectSymbolicLink)
        if fileManager.fileExists(atPath: rollbackRuntime.path) {
            try fileManager.removeItem(at: rollbackRuntime)
        }
        let hadPreviousRuntime = fileManager.fileExists(atPath: finalRuntime.path)
        if hadPreviousRuntime {
            try fileManager.moveItem(at: finalRuntime, to: rollbackRuntime)
        }
        do {
            try fileManager.moveItem(at: stagingRuntime, to: finalRuntime)
        } catch {
            if hadPreviousRuntime,
               !fileManager.fileExists(atPath: finalRuntime.path),
               fileManager.fileExists(atPath: rollbackRuntime.path) {
                try? fileManager.moveItem(at: rollbackRuntime, to: finalRuntime)
            }
            throw error
        }

        _ = PythonPathResolver.refresh()
        return output
    }

    /// Require a clean exit from one installer step; returns the combined
    /// stdout+stderr for the install log. Any other termination — non-zero exit,
    /// deadline, output cap, cancellation, launch failure — is an install error
    /// carrying a bounded tail of the subprocess's own output.
    private static func requireInstallerSuccess(
        _ result: BoundedSeparatedProcessResult,
        label: String
    ) throws -> String {
        switch result.termination {
        case .exited(0):
            return result.stdout + result.stderr
        case .exited(let status):
            throw installerError("\(label) exited \(status)\(installerOutputTail(result))")
        case .timedOut:
            throw installerError("\(label) did not finish in time and was stopped")
        case .outputLimitExceeded:
            throw installerError("\(label) exceeded the 1 MB output limit and was stopped")
        case .cancelled:
            throw installerError("\(label) was cancelled")
        case .launchFailed(let reason):
            throw installerError("\(label) could not start: \(reason)")
        }
    }

    /// Bounded tail of both streams for installer error messages.
    private static func installerOutputTail(_ result: BoundedSeparatedProcessResult) -> String {
        var parts: [String] = []
        let stderrTail = result.stderr.split(separator: "\n").suffix(8).joined(separator: "\n")
        let stdoutTail = result.stdout.split(separator: "\n").suffix(8).joined(separator: "\n")
        if !stderrTail.isEmpty { parts.append(stderrTail) }
        if !stdoutTail.isEmpty { parts.append(stdoutTail) }
        return parts.isEmpty ? "" : ": \(parts.joined(separator: " | "))"
    }

    /// One installer step through the hardened bounded runner: separate pipes,
    /// one deadline with SIGTERM→SIGKILL, 1 MB streaming cap, closed FDs on every
    /// path. Replaces the temp-log-file + `Data(contentsOf:)` + SIGTERM-only loop.
    private func runInstallerCommand(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> BoundedSeparatedProcessResult {
        await BoundedProcessRunner(timeout: timeout)
            .runSeparatingStreams(executable: executable, arguments: arguments)
    }

    /// P1-2: the bundled hashed lock, read and parsed before any installer command runs.
    nonisolated static func loadInstallerLock(_ lockURL: URL?) throws -> (ManagedRuntimeLock, URL) {
        guard let lockURL else {
            throw installerError("The app bundle is missing its dependency lock (requirements-location.lock)")
        }
        do {
            return (try ManagedRuntimeLock.parse(String(contentsOf: lockURL, encoding: .utf8)), lockURL)
        } catch {
            throw installerError("The dependency lock is unreadable or invalid: \(error)")
        }
    }

    /// P1-2 (owner condition 1): the staged runtime must hold exactly the lock — the
    /// pinned pymobiledevice3 and the exact name and version of every other installed
    /// distribution — before it may replace the live runtime.
    static func verifyStagedRuntimeMatchesLock(
        _ lock: ManagedRuntimeLock,
        probedVersion: String,
        stagingPython: String,
        runCommand: (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult
    ) async throws {
        guard probedVersion == lock.pinnedPymobiledevice3Version else {
            throw installerError(
                "pymobiledevice3 \(probedVersion) was installed; the lock pins \(lock.pinnedPymobiledevice3Version)"
            )
        }
        let inventoryResult = await runCommand(
            stagingPython,
            ["-c", ManagedRuntimeLock.installedDistributionsScript],
            30
        )
        _ = try requireInstallerSuccess(inventoryResult, label: "package inventory")
        guard let inventoryData = inventoryResult.stdout.data(using: .utf8),
              let installed = try? JSONDecoder().decode([String: String].self, from: inventoryData) else {
            throw installerError("The staged runtime's package inventory returned unreadable output")
        }
        let differences = lock.differences(installed: installed)
        guard differences.isEmpty else {
            throw installerError(
                "The staged runtime differs from the tested lock: \(differences.joined(separator: "; "))"
            )
        }
    }

    nonisolated static func installerError(_ message: String) -> NSError {
        NSError(
            domain: "PathChanger.ManagedRuntimeInstaller",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

extension DependencyValidator {
    /// Run complete dependency validation. Ignored while an install runs (AUD2-4): the install
    /// rechecks when it finishes, and a second check would race it. A second caller shares
    /// the check already running (PR 24 review round 2).
    func validateAll() async {
        guard !isChangingRuntime else {
            Logger.info("Dependency validation skipped: the runtime is being installed or rebuilt", category: .device)
            return
        }
        let check = validationInFlight ?? Task { await runValidation() }
        validationInFlight = check
        await check.value
        if validationInFlight == check { validationInFlight = nil }
    }
}

extension DependencyValidator {
    /// Admits one use of the runtime; false while it changes.
    func beginRuntimeHold() -> Bool {
        guard !isChangingRuntime else { return false }
        runtimeHolds += 1
        return true
    }

    func endRuntimeHold() {
        runtimeHolds -= 1
        guard runtimeHolds == 0 else { return }
        let waiters = runtimeHoldWaiters
        runtimeHoldWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func waitForRuntimeHolds() async {
        while runtimeHolds > 0 {
            await withCheckedContinuation { runtimeHoldWaiters.append($0) }
        }
    }
}

/// PR 18 review (owner 2026-12-18): while the managed runtime is installed or rebuilt, no tunnel
/// or location session starts, because each would launch the location helper from (or hash) a
/// managed Python that is being replaced. Refused, not queued: a rebuild can take minutes.
@MainActor
enum ManagedRuntimeChangeGate {
    static var refusalMessage: String {
        L10n.text("runtime.rebuild.refusal", "The location runtime is being rebuilt. Try again when it finishes.")
    }
    /// The validator whose change the gate reads; tests install their own.
    static var validator: () -> DependencyValidator = { .shared }

    /// True inside `holdingRuntime`: the holder's own launch goes ahead while a change waits for it.
    @TaskLocal static var isHoldingRuntime = false

    /// True while the runtime is installed or rebuilt (not logged), except to a holder.
    static var isChanging: Bool { validator().isChangingRuntime && !isHoldingRuntime }

    /// PR 24 review round 2: an automatic location burst waits here for a runtime change to end
    /// instead of being refused (and spent) or reapplying through a helper whose runtime is
    /// replaced. False when the waiting task was cancelled. PR 24 review round 3 (coderabbit):
    /// also false once the caller's recovery budget ends, and no recheck outlasts it.
    static func waitUntilUnchanged(
        sleeper: any RecoverySleeping,
        budgetEnded: () -> Bool = { false },
        cappedToBudget: (TimeInterval) -> TimeInterval = { $0 }
    ) async -> Bool {
        while isChanging, !Task.isCancelled {
            if budgetEnded() { return false }
            try? await sleeper.sleep(seconds: cappedToBudget(TunnelAutoReconnector.runtimeChangeRecheckSeconds))
        }
        return !Task.isCancelled
    }

    /// PR 24 review round 3 (cubic): an operation that stops what it must then start again (a
    /// foreign helper's replacement) runs as one use of the runtime. Refused before it begins
    /// while the runtime changes, so nothing is stopped; once admitted, a change that begins
    /// meanwhile waits for it to end, and its own launch is not refused.
    static func holdingRuntime<T>(_ action: String, _ body: () async throws -> T) async throws -> T {
        if isHoldingRuntime { return try await body() }
        try refuseIfChanging(action)
        let holder = validator()
        guard holder.beginRuntimeHold() else { throw ManagedRuntimeChangeError(message: refusalMessage) }
        defer { holder.endRuntimeHold() }
        return try await $isHoldingRuntime.withValue(true, operation: body)
    }

    /// The refusal while the runtime changes (logged with what it refused), nil otherwise.
    static func refusal(_ action: String) -> String? {
        guard isChanging else { return nil }
        Logger.info("\(action) refused: the managed location runtime is being installed or rebuilt", category: .device)
        return refusalMessage
    }

    /// A helper launch's check: throws the refusal while the runtime changes.
    static func refuseIfChanging(_ action: String) throws {
        if let refusal = refusal(action) { throw ManagedRuntimeChangeError(message: refusal) }
    }
}

/// A helper launch the gate refused.
struct ManagedRuntimeChangeError: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

extension AppState {
    /// Start Tunnel, Reconnect and Move refuse while the runtime changes, and say why.
    func refusedWhileRuntimeChanges(_ action: String) -> Bool {
        guard let refusal = ManagedRuntimeChangeGate.refusal(action) else { return false }
        statusMessage = refusal
        return true
    }
}
