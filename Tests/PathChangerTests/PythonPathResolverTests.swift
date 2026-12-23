//
//  PythonPathResolverTests.swift
//  PathChangerTests
//
//  Unit tests for PythonPathResolver
//

import XCTest
@testable import PathChanger

final class PythonPathResolverTests: XCTestCase {

    private var managedPythonPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PathChanger/runtime/location/bin/python3")
            .path
    }

    func testCandidatePolicyUsesOnlyManagedRuntime() {
        XCTAssertEqual(PythonPathResolver.candidatePaths, [managedPythonPath])
    }

    func testResolverChoosesManagedRuntime() {
        XCTAssertEqual(
            PythonPathResolver.resolvePath { $0 == self.managedPythonPath },
            managedPythonPath
        )
    }

    func testResolverRejectsHomebrewAndAppleInterpreters() {
        let externalPaths: Set<String> = [
            "/opt/homebrew/opt/python@3.13/bin/python3.13",
            "/usr/bin/python3",
        ]
        XCTAssertNil(PythonPathResolver.resolvePath { externalPaths.contains($0) })
    }

    func testResolverReturnsNilWhenManagedRuntimeIsNotExecutable() {
        XCTAssertNil(PythonPathResolver.resolvePath { _ in false })
    }

    private static let bundledLock = "/Applications/PathChanger.app/Contents/Resources/requirements-location.lock"

    /// P1-2 (owner, 2026-11-30): install only the hashed lock, wheels only, isolated
    /// from user pip configuration. (Replaces the rolling-latest `pip install -U
    /// pymobiledevice3` check.)
    func testManagedInstallUsesTheHashedLockWheelsOnly() {
        XCTAssertEqual(
            PythonPathResolver.pymobiledevice3InstallArguments(for: managedPythonPath, lockPath: Self.bundledLock),
            [
                "-m", "pip", "install", "--isolated", "--disable-pip-version-check", "--no-input",
                "--require-hashes", "--only-binary", ":all:", "-r", Self.bundledLock
            ]
        )
        for relative in ["requirements-location.lock", "", "./requirements-location.lock"] {
            XCTAssertEqual(
                PythonPathResolver.pymobiledevice3InstallArguments(for: managedPythonPath, lockPath: relative),
                [],
                "a non-absolute lock path '\(relative)' must be refused"
            )
        }
    }

    /// P1-2: Python 3.13 only (patch updates allowed). (Replaces the test that
    /// preferred the newest pyenv interpreter, 3.14.1.)
    func testBootstrapCandidatesUseTheNewestPython313Only() throws {
        let pyenvRoot = try Self.createTemporaryPyenvRoot(versions: ["3.12.11", "3.13.2", "3.13.14", "3.14.1"])
        let candidates = PythonPathResolver.bootstrapPythonCandidates(
            pyenvRoot: pyenvRoot,
            homebrewRoots: ["/opt/homebrew/opt"]
        )
        XCTAssertEqual(candidates, [
            pyenvRoot + "/versions/3.13.14/bin/python3",
            pyenvRoot + "/versions/3.13.2/bin/python3",
            "/opt/homebrew/opt/python@3.13/bin/python3.13"
        ])

        let only314 = try Self.createTemporaryPyenvRoot(versions: ["3.12.11", "3.14.1"])
        XCTAssertEqual(
            PythonPathResolver.bootstrapPythonCandidates(pyenvRoot: only314, homebrewRoots: ["/opt/homebrew/opt"]),
            ["/opt/homebrew/opt/python@3.13/bin/python3.13"],
            "pyenv without a 3.13 must fall back to Homebrew python@3.13 only"
        )
    }

    private static func createTemporaryPyenvRoot(versions: [String]) throws -> String {
        let root = NSTemporaryDirectory() + "pyenv-test-\(UUID().uuidString)"
        for version in versions {
            try FileManager.default.createDirectory(
                atPath: root + "/versions/\(version)/bin",
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(
                atPath: root + "/versions/\(version)/bin/python3",
                contents: nil
            )
        }
        return root
    }

    func testInstallPlannerRejectsExternalInterpreters() {
        XCTAssertEqual(
            PythonPathResolver.pymobiledevice3InstallArguments(
                for: "/opt/homebrew/opt/python@3.13/bin/python3.13",
                lockPath: Self.bundledLock
            ),
            []
        )
        XCTAssertEqual(
            PythonPathResolver.pymobiledevice3InstallArguments(for: "/usr/bin/python3", lockPath: Self.bundledLock),
            []
        )
    }

    /// P1-2: only Python 3.13 is supported. (Replaces the floor test that accepted
    /// 3.14 and 4.0.)
    func testOnlyPython313IsSupported() {
        XCTAssertEqual(PythonPathResolver.requiredPythonVersion.major, 3)
        XCTAssertEqual(PythonPathResolver.requiredPythonVersion.minor, 13)
        XCTAssertTrue(PythonPathResolver.isSupportedPythonVersion(major: 3, minor: 13))
        for (major, minor) in [(3, 12), (3, 14), (4, 0), (4, 13), (2, 13)] {
            XCTAssertFalse(PythonPathResolver.isSupportedPythonVersion(major: major, minor: minor), "\(major).\(minor)")
        }
    }

    func testFuturePymobiledeviceVersionIsAcceptedWhenCapabilitiesArePresent() throws {
        XCTAssertNoThrow(
            try PythonPathResolver.validatePymobiledevice3Capabilities(
                version: "99.0.0",
                available: PythonPathResolver.requiredPymobiledevice3Capabilities
            )
        )
    }

    func testAnyPymobiledeviceVersionIsRejectedWhenCapabilityIsMissing() {
        var available = PythonPathResolver.requiredPymobiledevice3Capabilities
        available.remove("preferred_rsd_tunnel")

        XCTAssertThrowsError(
            try PythonPathResolver.validatePymobiledevice3Capabilities(
                version: ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion,
                available: available
            )
        ) { error in
            guard case PythonResolverError.pymobiledevice3CapabilitiesMissing(
                let version,
                let missing
            ) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(version, ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion)
            XCTAssertEqual(missing, ["preferred_rsd_tunnel"])
        }
    }

    func testPymobiledevice3FloorRemainsDiagnosticOnly() {
        XCTAssertEqual(ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion, "11.12.5")
    }

    func testCapabilityProbeUsesTheSameProviderModulesAsLocationBridge() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resolverSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/PythonPathResolver.swift"),
            encoding: .utf8
        )
        let bridgeSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("scripts/location_bridge.py"),
            encoding: .utf8
        )
        let requiredModules = [
            "pymobiledevice3.services.dvt.instruments.dvt_provider",
            "pymobiledevice3.remote.rsd_tunnel",
        ]

        for module in requiredModules {
            XCTAssertTrue(resolverSource.contains(module), "Resolver probe must import \(module)")
            XCTAssertTrue(bridgeSource.contains(module), "Bridge must import \(module)")
        }
        XCTAssertFalse(resolverSource.contains("pymobiledevice3.services.dvt.dvt_secure_socket_proxy"))
        XCTAssertFalse(resolverSource.contains("pymobiledevice3.tunneld.server\", \"PreferredRsdTunnel"))
    }

    func testPathIsNotEmpty() {
        let path = PythonPathResolver.path
        XCTAssertFalse(path.isEmpty, "Python path should not be empty")
    }

    func testPathIsAbsolute() {
        let path = PythonPathResolver.path
        XCTAssertTrue(path.hasPrefix("/"), "Python path should be absolute")
    }

    func testIsAvailable() throws {
        // CI-TESTS: the managed runtime is installed on the owner's Mac, not on a CI host.
        try PathChangerTestEnvironment.skipUnlessManagedRuntimeTestsEnabled("Asserts that the managed Python runtime is installed.")
        XCTAssertTrue(PythonPathResolver.isAvailable, "Python 3 should be available on this system")
    }

    func testRefreshReturnsPath() {
        let path = PythonPathResolver.refresh()
        XCTAssertFalse(path.isEmpty, "Refresh should return a valid path")
    }

    func testConsistentPath() {
        let path1 = PythonPathResolver.path
        let path2 = PythonPathResolver.path
        XCTAssertEqual(path1, path2, "Path should be consistent between calls")
    }

    func testVersionAsync() async {
        let version = await PythonPathResolver.version()

        if PythonPathResolver.isAvailable {
            XCTAssertNotNil(version, "Version should be available if Python is installed")
            XCTAssertTrue(version?.contains("Python") ?? false, "Version should contain 'Python'")
        }
    }

    // MARK: - F-08: bounded probe runner

    /// The capability probe runs through the injectable bounded runner and decodes
    /// its JSON report from stdout only — stderr noise must never contaminate it.
    func testCapabilityProbeDecodesStdoutOnly() async throws {
        let original = PythonPathResolver.probeRunner
        defer { PythonPathResolver.probeRunner = original }
        let capabilityList = PythonPathResolver.requiredPymobiledevice3Capabilities
            .sorted().map { "\"\($0)\"" }.joined(separator: ",")
        let json = "{\"version\":\"99.0.0\",\"capabilities\":[\(capabilityList)]}"
        PythonPathResolver.probeRunner = { _, _, _ in
            BoundedSeparatedProcessResult(
                termination: .exited(0),
                stdout: json,
                stderr: "WARNING: noisy import diagnostic"
            )
        }

        try await PythonPathResolver.validatePymobiledevice3()
    }

    /// A non-zero probe exit is "not installed", never a silently accepted report.
    func testCapabilityProbeNonZeroExitReportsNotInstalled() async {
        let original = PythonPathResolver.probeRunner
        defer { PythonPathResolver.probeRunner = original }
        PythonPathResolver.probeRunner = { _, _, _ in
            BoundedSeparatedProcessResult(
                termination: .exited(1),
                stdout: "",
                stderr: "Traceback…\nModuleNotFoundError: pymobiledevice3"
            )
        }

        do {
            try await PythonPathResolver.validatePymobiledevice3()
            XCTFail("a failed probe must throw")
        } catch {
            guard case PythonResolverError.pymobiledevice3NotInstalled = error else {
                return XCTFail("expected pymobiledevice3NotInstalled, got \(error)")
            }
        }
    }

    /// The deterministic deadline ends a hung probe: SIGTERM→SIGKILL via the runner.
    func testCapabilityProbeTimeoutReportsNotInstalled() async {
        let original = PythonPathResolver.probeRunner
        defer { PythonPathResolver.probeRunner = original }
        PythonPathResolver.probeRunner = { _, _, _ in
            BoundedSeparatedProcessResult(termination: .timedOut, stdout: "", stderr: "")
        }

        do {
            try await PythonPathResolver.validatePymobiledevice3()
            XCTFail("a timed-out probe must throw")
        } catch {
            guard case PythonResolverError.pymobiledevice3NotInstalled = error else {
                return XCTFail("expected pymobiledevice3NotInstalled, got \(error)")
            }
        }
    }

    /// JSON that only appears on stderr is not a valid probe report: stdout is the
    /// protocol channel, stderr is diagnostics.
    func testCapabilityProbeJsonOnStderrOnlyIsRejected() async {
        let original = PythonPathResolver.probeRunner
        defer { PythonPathResolver.probeRunner = original }
        let capabilityList = PythonPathResolver.requiredPymobiledevice3Capabilities
            .sorted().map { "\"\($0)\"" }.joined(separator: ",")
        PythonPathResolver.probeRunner = { _, _, _ in
            BoundedSeparatedProcessResult(
                termination: .exited(0),
                stdout: "",
                stderr: "{\"version\":\"99.0.0\",\"capabilities\":[\(capabilityList)]}"
            )
        }

        do {
            try await PythonPathResolver.validatePymobiledevice3()
            XCTFail("a report that exists only on stderr must not validate")
        } catch {
            guard case PythonResolverError.pymobiledevice3NotInstalled = error else {
                return XCTFail("expected pymobiledevice3NotInstalled, got \(error)")
            }
        }
    }

    func testProbeRunnerAccessIsThreadSafeUnderConcurrentReadsAndWrites() async {
        let original = PythonPathResolver.probeRunner
        defer { PythonPathResolver.probeRunner = original }
        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            if idx.isMultiple(of: 3) {
                PythonPathResolver.probeRunner = { _, _, _ in
                    BoundedSeparatedProcessResult(termination: .exited(0), stdout: "iter-\(idx)", stderr: "")
                }
            } else {
                _ = PythonPathResolver.probeRunner
            }
        }
        PythonPathResolver.probeRunner = { _, _, _ in
            BoundedSeparatedProcessResult(termination: .exited(0), stdout: "bl018-sentinel", stderr: "")
        }
        let observed = await PythonPathResolver.probeRunner("/usr/bin/true", [], 1)
        XCTAssertEqual(observed.stdout, "bl018-sentinel", "probeRunner setter must persist assigned closures")
    }

    // MARK: - F-07: PEP 440-safe version floor

    /// Pre-release suffixes (`rc`/`a`/`b`/`dev`), post releases, epochs, and plain
    /// releases all parse without trapping; the floor comparison accounts for
    /// major/minor/patch and suffix ordering.
    func testPymobiledevice3VersionFloorHandlesPreReleaseSuffixes() {
        for version in [
            "12.0rc1", "12.0a1", "12.0b1", "12.0", "12.0.post1",
            "11.12.5", "11.12.10", "13.0.0", "12",
        ] {
            XCTAssertTrue(
                PythonPathResolver.isPymobiledevice3VersionAtLeastFloor(version),
                "\(version) must meet the \(ManagedLocationRuntimeContract.pymobiledevice3MinimumVersion) floor"
            )
        }
        for version in [
            "11.12.4", "11.11.9", "10.9.9",
            "11.12.5rc1", "11.12.5a1", "11.12.5.dev1",
            "not-a-version", "", "  ",
        ] {
            XCTAssertFalse(
                PythonPathResolver.isPymobiledevice3VersionAtLeastFloor(version),
                "\(version) is below the floor or unparseable"
            )
        }
    }

    /// pyenv `versions/` entries are plain `major.minor[.patch]` directory names.
    /// Prerelease suffixes, build metadata, extra components, and unrelated
    /// directories are not interpreters PathChanger may bootstrap from (F-07).
    func testBootstrapCandidatesRejectNonNumericPyenvDirectoryNames() throws {
        let root = try Self.createTemporaryPyenvRoot(versions: [
            "3.13", "3.13.1", "3.13.0rc1", "3.13.0-evil", "3.13.1.2",
            "latest", "3.13.1+local",
        ])
        let candidates = PythonPathResolver.bootstrapPythonCandidates(
            pyenvRoot: root,
            homebrewRoots: []
        )
        XCTAssertEqual(
            Set(candidates),
            [
                root + "/versions/3.13/bin/python3",
                root + "/versions/3.13.1/bin/python3",
            ],
            "only strict major.minor[.patch] pyenv directories are bootstrap candidates"
        )
    }
}
