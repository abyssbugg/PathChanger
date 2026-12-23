//
//  PythonPathResolver.swift
//  PathChanger
//
//  Dynamic Python 3 path resolution for pymobiledevice3 integration
//  Enhanced with validation and dependency checking
//

import Foundation

enum ManagedLocationRuntimeContract {
    static let pythonSnapshotVersion = "3.13"
    /// Diagnostic floor for an existing runtime's probe. The managed runtime itself
    /// installs the exact pin in the bundled hashed lock (P1-2, owner 2026-11-30;
    /// replaces the 2026-10-23 rolling-latest policy), and staging refuses anything else.
    static let pymobiledevice3MinimumVersion = "11.12.5"
}

/// Errors that can occur during Python path resolution and dependency validation
enum PythonResolverError: Error, LocalizedError {
    case pythonNotFound
    case pythonNotExecutable(String)
    case pymobiledevice3NotInstalled
    case pymobiledevice3CapabilitiesMissing(version: String, missing: [String])
    case invalidPythonVersion(String)

    var errorDescription: String? {
        switch self {
        case .pythonNotFound:
            return "No supported Python 3 executable was found"
        case .pythonNotExecutable(let path):
            return "Python 3 found at '\(path)' but is not executable"
        case .pymobiledevice3NotInstalled:
            return "pymobiledevice3 is not installed"
        case .pymobiledevice3CapabilitiesMissing(let version, let missing):
            return "pymobiledevice3 \(version) is missing required capabilities: \(missing.joined(separator: ", "))"
        case .invalidPythonVersion(let version):
            return "Python version \(version) is not supported; PathChanger's managed runtime requires Python \(PythonPathResolver.requiredPythonVersion.major).\(PythonPathResolver.requiredPythonVersion.minor). \(PythonPathResolver.python313InstallInstruction)"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .pythonNotFound:
            return "Install a managed Homebrew Python that meets PathChanger's capability floor, then rebuild the runtime snapshot"
        case .pythonNotExecutable:
            return "Check file permissions for the Python executable"
        case .pymobiledevice3NotInstalled:
            return "Rebuild the managed runtime to install the latest pymobiledevice3"
        case .pymobiledevice3CapabilitiesMissing:
            return "Update PathChanger's reviewed dependency snapshot to a pymobiledevice3 build that provides every required capability"
        case .invalidPythonVersion:
            return "Install a managed Python runtime that meets PathChanger's capability floor"
        }
    }
}

/// Resolves the Python 3 executable path using the app's fixed candidate policy.
enum PythonPathResolver {

    /// PathChanger executes only its deterministic managed runtime.
    /// Homebrew Python is a bootstrap dependency and is never used directly by the app.
    static var managedPythonPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PathChanger/runtime/location/bin/python3")
            .path
    }

    static var candidatePaths: [String] {
        [managedPythonPath]
    }

    /// Cached resolved path
    private static var _resolvedPath: String?
    private static let cacheLock = NSLock()

    /// P1-2 (owner, 2026-11-30): the managed runtime runs Python 3.13 only; patch
    /// releases are allowed. The hashed lock is compiled for this minor version.
    static let requiredPythonVersion = (major: 3, minor: 13)

    /// What to do when no Python 3.13 is available or a runtime runs another version
    /// (P1-2b, owner 2026-12-01: say exactly what to do, never a vague failure).
    static var python313InstallInstruction: String {
        let version = "\(requiredPythonVersion.major).\(requiredPythonVersion.minor)"
        return "Install Python \(version) (brew install python@\(version), or pyenv install \(version)), "
            + "then press Install pymobiledevice3."
    }

    static let requiredPymobiledevice3Capabilities: Set<String> = [
        "create_using_tcp",
        "create_using_usbmux",
        "dvt_provider",
        "location_simulation",
        "preferred_rsd_tunnel",
        "remote_service_discovery",
    ]

    static func isSupportedPythonVersion(major: Int, minor: Int) -> Bool {
        major == requiredPythonVersion.major && minor == requiredPythonVersion.minor
    }

    static func validatePymobiledevice3Capabilities(
        version: String,
        available: Set<String>
    ) throws {
        let missing = requiredPymobiledevice3Capabilities.subtracting(available).sorted()
        guard missing.isEmpty else {
            throw PythonResolverError.pymobiledevice3CapabilitiesMissing(
                version: version,
                missing: missing
            )
        }
    }

    /// Whether a pymobiledevice3 version string meets the diagnostic floor
    /// (`pymobiledevice3MinimumVersion`). Parses PEP 440 release tuples and
    /// `a`/`b`/`rc`/`dev`/`post` suffixes without ever trapping — the old
    /// `int(p)` split crashed on `12.0rc1` and ignored the patch component
    /// (F-07). Unparseable input fails closed. The six-capability probe remains
    /// the real install gate; this floor is defense in depth.
    static func isPymobiledevice3VersionAtLeastFloor(_ version: String) -> Bool {
        guard let candidate = Pymobiledevice3Version(version),
              let floor = Pymobiledevice3Version(
                  ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion
              ) else {
            return false
        }
        return candidate >= floor
    }

    /// Get the Python 3 executable path
    /// Uses cached value if available, otherwise discovers dynamically
    /// - Returns: Path to Python 3 executable
    /// - Warning: Does NOT validate installation, use `validateInstallation()` for that
    static var path: String {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = _resolvedPath {
            return cached
        }

        let resolved = resolvePath() ?? candidatePaths[candidatePaths.count - 1]
        _resolvedPath = resolved
        return resolved
    }

    /// Force re-resolve the Python path (clears cache)
    static func refresh() -> String {
        let resolved = resolvePath() ?? candidatePaths[candidatePaths.count - 1]
        cacheLock.lock()
        _resolvedPath = resolved
        cacheLock.unlock()
        return resolved
    }

    /// pyenv `versions/` entries are plain `major.minor[.patch]` directory names.
    /// Prerelease suffixes (`3.13.0rc1`), build metadata (`3.13.1+local`), extra
    /// components, and unrelated directories are not interpreters PathChanger may
    /// bootstrap from — the old `compactMap { Int($0) }` silently truncated them
    /// into valid-looking versions (F-07).
    private static let pyenvVersionDirectoryPattern = try? NSRegularExpression(
        pattern: #"^\d+\.\d+(\.\d+)?$"#
    )

    /// Bootstrap interpreters used only to *create* the managed runtime venv.
    /// Policy: pyenv first (owner, 2026-10-23) — the newest pyenv-managed Python 3.13.x,
    /// then Homebrew python@3.13. Only 3.13 qualifies (P1-2, owner 2026-11-30).
    /// The app itself still executes only the managed runtime, never these interpreters.
    static func bootstrapPythonCandidates(pyenvRoot: String, homebrewRoots: [String]) -> [String] {
        let versionsDir = URL(fileURLWithPath: pyenvRoot).appendingPathComponent("versions")
        let pyenvCandidates = (try? FileManager.default.contentsOfDirectory(atPath: versionsDir.path))?
            .compactMap { name -> (components: [Int], path: String)? in
                let nameRange = NSRange(name.startIndex..., in: name)
                guard let pattern = pyenvVersionDirectoryPattern,
                      pattern.firstMatch(in: name, range: nameRange) != nil else { return nil }
                var parts: [Int] = []
                for component in name.split(separator: ".") {
                    guard let value = Int(component) else { return nil }
                    parts.append(value)
                }
                guard parts.count >= 2,
                      isSupportedPythonVersion(major: parts[0], minor: parts[1]) else { return nil }
                return (parts, versionsDir.appendingPathComponent(name).appendingPathComponent("bin/python3").path)
            }
            .sorted { lhs, rhs in
                for (l, r) in zip(lhs.components, rhs.components) where l != r { return l > r }
                return lhs.components.count > rhs.components.count
            }
            .map(\.path) ?? []
        let homebrewCandidates = homebrewRoots.flatMap { root in
            ["\(root)/python@\(requiredPythonVersion.major).\(requiredPythonVersion.minor)/bin/python\(requiredPythonVersion.major).\(requiredPythonVersion.minor)"]
        }
        return pyenvCandidates + homebrewCandidates
    }

    static var bootstrapPythonCandidates: [String] {
        bootstrapPythonCandidates(
            pyenvRoot: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pyenv").path,
            homebrewRoots: ["/opt/homebrew/opt", "/usr/local/opt"]
        )
    }

    /// Build the hashed-lock installation command (P1-2) only for the final managed
    /// runtime or a deterministic sibling staging runtime created for atomic replacement.
    /// `--require-hashes` makes pip refuse any file whose hash is not in the lock;
    /// `--only-binary :all:` refuses source builds; `--isolated` ignores user pip
    /// configuration (index URLs included). `lockPath` must be absolute.
    /// `managedPythonPath` is injectable so the staged-rebuild tests can point the
    /// same policy check at a temporary runtime tree.
    static func pymobiledevice3InstallArguments(
        for pythonPath: String,
        lockPath: String,
        managedPythonPath: String = PythonPathResolver.managedPythonPath
    ) -> [String] {
        let candidatePython = URL(fileURLWithPath: pythonPath).standardizedFileURL
        let managedPython = URL(fileURLWithPath: managedPythonPath).standardizedFileURL
        let candidateRuntime = candidatePython.deletingLastPathComponent().deletingLastPathComponent()
        let managedRuntime = managedPython.deletingLastPathComponent().deletingLastPathComponent()
        let isStagingRuntime = candidateRuntime.deletingLastPathComponent() == managedRuntime.deletingLastPathComponent() &&
            candidateRuntime.lastPathComponent.hasPrefix("location.staging-") &&
            candidatePython.lastPathComponent == "python3" &&
            candidatePython.deletingLastPathComponent().lastPathComponent == "bin"
        guard candidatePython == managedPython || isStagingRuntime,
              lockPath.hasPrefix("/") else { return [] }
        return [
            "-m", "pip", "install", "--isolated", "--disable-pip-version-check", "--no-input",
            "--require-hashes", "--only-binary", ":all:", "-r", lockPath
        ]
    }

    /// Check if Python 3 is available and executable
    static var isAvailable: Bool {
        let pythonPath = path
        return FileManager.default.fileExists(atPath: pythonPath) &&
               FileManager.default.isExecutableFile(atPath: pythonPath)
    }

    // MARK: - Validation Methods

    /// Validate complete Python installation
    /// - Throws: PythonResolverError if validation fails
    static func validateInstallation() async throws {
        // Check Python exists and is executable
        let pythonPath = path

        guard FileManager.default.fileExists(atPath: pythonPath) else {
            throw PythonResolverError.pythonNotFound
        }

        guard FileManager.default.isExecutableFile(atPath: pythonPath) else {
            throw PythonResolverError.pythonNotExecutable(pythonPath)
        }

        // Validate Python version
        try await checkPythonVersion()
    }

    /// Validate all dependencies (Python + pymobiledevice3)
    /// - Throws: PythonResolverError if any dependency is missing or invalid
    static func validateDependencies() async throws {
        // First validate Python installation
        try await validateInstallation()

        // Then check pymobiledevice3
        try await validatePymobiledevice3()
    }

    /// Check Python version meets minimum requirements
    /// - Throws: PythonResolverError if version is too old or cannot be determined
    static func checkPythonVersion() async throws {
        guard let versionString = await version() else {
            throw PythonResolverError.pythonNotFound
        }

        // Parse version (e.g., "Python 3.9.6" -> 3.9)
        let components = versionString.components(separatedBy: " ")
        guard components.count >= 2,
              let versionPart = components.last(where: { $0.contains(".") }) else {
            throw PythonResolverError.invalidPythonVersion(versionString)
        }

        let versionNumbers = versionPart.components(separatedBy: ".")
        guard versionNumbers.count >= 2,
              let major = Int(versionNumbers[0]),
              let minor = Int(versionNumbers[1]) else {
            throw PythonResolverError.invalidPythonVersion(versionString)
        }

        guard isSupportedPythonVersion(major: major, minor: minor) else {
            throw PythonResolverError.invalidPythonVersion("\(major).\(minor)")
        }
    }

    /// The installed pymobiledevice3's version and the capabilities it provides, as the
    /// capability probe prints them.
    struct Pymobiledevice3CapabilityReport: Decodable, Equatable {
        let version: String
        let capabilities: [String]
    }

    /// Returns true only when the installed package provides every capability PathChanger uses.
    static func isPymobiledevice3Installed() async -> Bool {
        do {
            try await validatePymobiledevice3()
            return true
        } catch {
            return false
        }
    }

    /// Validate pymobiledevice3 by executable capabilities, not an exact package version.
    static func validatePymobiledevice3() async throws {
        let report = try await checkPymobiledevice3Installation()
        try validatePymobiledevice3Capabilities(
            version: report.version,
            available: Set(report.capabilities)
        )
    }

    /// The six-capability probe: imports each module and attribute PathChanger uses and
    /// prints `{"version": ..., "capabilities": [...]}`. Read-only: it touches no device.
    static let pymobiledevice3CapabilityProbeScript = #"""
        import importlib
        import json
        from importlib.metadata import version

        checks = (
            ("create_using_tcp", "pymobiledevice3.lockdown", "create_using_tcp"),
            ("create_using_usbmux", "pymobiledevice3.lockdown", "create_using_usbmux"),
            ("dvt_provider", "pymobiledevice3.services.dvt.instruments.dvt_provider", "DvtProvider"),
            ("location_simulation", "pymobiledevice3.services.dvt.instruments.location_simulation", "LocationSimulation"),
            ("preferred_rsd_tunnel", "pymobiledevice3.remote.rsd_tunnel", "PreferredRsdTunnel"),
            ("remote_service_discovery", "pymobiledevice3.remote.remote_service_discovery", "RemoteServiceDiscoveryService"),
        )
        available = []
        for name, module_name, attribute_name in checks:
            try:
                module = importlib.import_module(module_name)
                getattr(module, attribute_name)
                available.append(name)
            except (ImportError, AttributeError):
                pass
        print(json.dumps({
            "version": version("pymobiledevice3"),
            "capabilities": sorted(available),
        }, separators=(",", ":")))
        """#

    /// The bounded subprocess boundary every resolver probe runs through (F-08):
    /// separate stdout/stderr pipes, one deadline with SIGTERM→SIGKILL escalation,
    /// a 1 MB streaming cap, and an explicit exit status — replacing the old
    /// poll-then-`readDataToEndOfFile` pattern that could deadlock at ~64 KiB and
    /// only ever sent SIGTERM. Injectable so tests never spawn an interpreter;
    /// production uses `BoundedProcessRunner`.
    typealias ProbeRunner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async -> BoundedSeparatedProcessResult

    private static let probeRunnerLock = NSLock()
    private static var _probeRunner: ProbeRunner = { executable, arguments, timeout in
        await BoundedProcessRunner(timeout: timeout)
            .runSeparatingStreams(executable: executable, arguments: arguments)
    }

    static var probeRunner: ProbeRunner {
        get { probeRunnerLock.withLock { _probeRunner } }
        set { probeRunnerLock.withLock { _probeRunner = newValue } }
    }

    private static func checkPymobiledevice3Installation() async throws
        -> Pymobiledevice3CapabilityReport
    {
        // The report's JSON lives on stdout only; stderr carries interpreter
        // warnings that must never contaminate the decode (F-08/F-14). A non-zero
        // exit, timeout, launch failure, or undecodable report all mean "not
        // installed" — the probe never silently accepts partial output.
        let runner = probeRunner
        let result = await runner(path, ["-c", pymobiledevice3CapabilityProbeScript], 5)
        guard result.termination == .exited(0),
              let data = result.stdout.data(using: .utf8),
              let report = try? JSONDecoder().decode(
                  Pymobiledevice3CapabilityReport.self,
                  from: data
              ) else {
            throw PythonResolverError.pymobiledevice3NotInstalled
        }
        return report
    }

    // MARK: - Helper Methods

    /// Get the Python version string through the same bounded boundary (F-08):
    /// stdout is the protocol channel; stderr is accepted only as a fallback for
    /// ancient interpreters that printed `--version` there.
    static func version() async -> String? {
        guard isAvailable else { return nil }

        let runner = probeRunner
        let result = await runner(path, ["--version"], 5)
        guard result.termination == .exited(0) else { return nil }

        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty { return stdout }
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return stderr.isEmpty ? nil : stderr
    }

    // MARK: - Private

    static func resolvePath(
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidatePaths.first(where: isExecutable)
    }
}

/// A PEP 440 version reduced to what the diagnostic floor comparison needs:
/// epoch, numeric release components, and pre/post phase ordering.
///
/// Parsing never traps. Local (`+…`) segments are dropped — pymobiledevice3 does
/// not ship them and the capability probe, not this floor, is the install gate.
/// Ordering follows PEP 440 for the phases that occur in practice:
/// `dev` < `a`/`alpha` < `b`/`beta` < `rc`/`c`/`pre`/`preview` < final < `post`.
private struct Pymobiledevice3Version: Comparable {
    enum Phase: Int, Comparable {
        case dev = 0
        case alpha = 1
        case beta = 2
        case rc = 3
        case final = 4
        case post = 5

        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let epoch: Int
    /// Numeric release components (`12.0rc1` → `[12, 0]`); missing components
    /// compare as 0, so `[12, 0]` == `[12, 0, 0]`.
    let release: [Int]
    let phase: Phase
    let phaseNumber: Int

    init?(_ string: String) {
        var text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Local version segment never affects this comparison.
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }

        // Epoch prefix `N!`.
        var epoch = 0
        if let bang = text.firstIndex(of: "!") {
            guard let parsed = Int(text[..<bang]) else { return nil }
            epoch = parsed
            text = String(text[text.index(after: bang)...])
        }

        // Release: the leading run of ASCII digits and dots.
        var releaseEnd = text.startIndex
        while releaseEnd < text.endIndex,
              text[releaseEnd].isNumber || text[releaseEnd] == "." {
            releaseEnd = text.index(after: releaseEnd)
        }
        let releaseParts = text[..<releaseEnd].split(separator: ".")
        guard !releaseParts.isEmpty,
              releaseParts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        var release: [Int] = []
        release.reserveCapacity(releaseParts.count)
        for part in releaseParts {
            guard let value = Int(part) else { return nil }
            release.append(value)
        }

        // Suffix: everything after the release run (`rc1`, `a1`, `.post1`, …).
        let suffix = String(text[releaseEnd...])
            .trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            .lowercased()

        var phase: Phase = .final
        if suffix.isEmpty {
            phase = .final
        } else if suffix.hasPrefix("dev") {
            phase = .dev
        } else if suffix.hasPrefix("post") || suffix.hasPrefix("rev") {
            phase = .post
        } else if suffix.hasPrefix("a") {
            // `a` and `alpha` are the same PEP 440 phase.
            phase = .alpha
        } else if suffix.hasPrefix("b") {
            // `b` and `beta` are the same PEP 440 phase.
            phase = .beta
        } else {
            // `rc`, `c`, `pre`, `preview` all normalize to release candidates.
            phase = .rc
        }

        // The phase number is the first digit run in the suffix (`rc1` → 1,
        // `a`/`b`/`rc` bare → 0). Combined segments like `a1.dev1` collapse to
        // their first number — an accepted subset for a diagnostic floor.
        let digits = suffix.drop(while: { !$0.isNumber })
        let numberText = digits.prefix(while: { $0.isNumber })
        let phaseNumber = Int(numberText) ?? 0

        self.epoch = epoch
        self.release = release
        self.phase = phase
        self.phaseNumber = phaseNumber
    }

    static func < (lhs: Pymobiledevice3Version, rhs: Pymobiledevice3Version) -> Bool {
        if lhs.epoch != rhs.epoch { return lhs.epoch < rhs.epoch }
        let count = max(lhs.release.count, rhs.release.count)
        for index in 0..<count {
            let l = index < lhs.release.count ? lhs.release[index] : 0
            let r = index < rhs.release.count ? rhs.release[index] : 0
            if l != r { return l < r }
        }
        if lhs.phase != rhs.phase { return lhs.phase < rhs.phase }
        return lhs.phaseNumber < rhs.phaseNumber
    }
}
