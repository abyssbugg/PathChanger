import Foundation
import XCTest
@testable import PathChanger

final class DependencyLockTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testNoPinnedRequirementArtifactsRemain() throws {
        for name in ["requirements-location.in", "requirements-location.lock"] {
            let url = repositoryRoot.appendingPathComponent(name)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path),
                "\(name) must not exist: PathChanger tracks rolling-latest pymobiledevice3 (owner policy 2026-10-23), not a pinned snapshot"
            )
        }
    }

    func testManagedInstallerTracksRollingLatestPymobiledevice3() throws {
        let validatorSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/DependencyValidator.swift"),
            encoding: .utf8
        )
        let resolverSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/PythonPathResolver.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(validatorSource.contains("requirements-location.lock"), "Installer must not depend on a lock snapshot")
        XCTAssertFalse(validatorSource.contains("--require-hashes"), "Rolling-latest installs are not hash-locked")
        XCTAssertTrue(validatorSource.contains("bootstrapPythonCandidates"), "Installer must use the resolver's bootstrap candidate policy")
        XCTAssertTrue(resolverSource.contains(".pyenv"), "Bootstrap candidates must prefer a pyenv-managed interpreter")
        XCTAssertFalse(resolverSource.contains("--require-hashes"), "Install arguments must not be hash-locked")
    }

    @MainActor
    func testMissingManagedRuntimeOffersDeterministicInstaller() {
        let validator = DependencyValidator.shared
        let originalErrors = validator.errors
        defer { validator.errors = originalErrors }

        validator.errors = [
            DependencyValidator.ValidationError(
                type: .pythonMissing,
                message: "Managed runtime missing",
                suggestion: "Rebuild it"
            )
        ]

        XCTAssertTrue(validator.canInstallPymobiledevice3)
    }

    func testManagedInstallerSerializesAndRejectsSymlinkedRuntimePaths() throws {
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/DependencyValidator.swift"),
            encoding: .utf8
        )
        guard let start = source.range(of: "private func rebuildManagedRuntime() async throws -> String")?.lowerBound,
              let end = source.range(of: "private func runInstallerCommand", range: start..<source.endIndex)?.lowerBound else {
            return XCTFail("Missing managed runtime installer implementation")
        }
        let installer = String(source[start..<end])
        XCTAssertTrue(installer.contains("O_CREAT | O_RDWR | O_NOFOLLOW"), "Installer must open a stable non-symlink lock inode")
        XCTAssertTrue(installer.contains("flock(lockDescriptor, LOCK_EX | LOCK_NB)"), "Installer must acquire a non-blocking advisory lock")
        XCTAssertTrue(installer.contains("flock(lockDescriptor, LOCK_UN)"), "Installer must release its advisory lock")
        XCTAssertFalse(installer.contains("O_EXCL"), "Crash-stale exclusive marker files must not block future installs")
        XCTAssertFalse(installer.contains("unlink(installLock.path)"), "Advisory lock inodes must remain stable across contenders")
        XCTAssertTrue(installer.contains("destinationOfSymbolicLink"), "Installer must reject symlinked runtime paths")
    }

    func testBuiltAppContainsRequiredLocationResources() throws {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.pathchanger.app")
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        for relativePath in [
            "location_bridge.py",
            "en.lproj/Localizable.strings",
            "ja.lproj/Localizable.strings",
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: resources.appendingPathComponent(relativePath).path),
                "Built application is missing \(relativePath)"
            )
        }
        for (resource, source) in [
            ("location_bridge.py", "scripts/location_bridge.py"),
        ] {
            let bundled = resources.appendingPathComponent(resource)
            if FileManager.default.fileExists(atPath: bundled.path) {
                XCTAssertEqual(
                    try Data(contentsOf: bundled),
                    try Data(contentsOf: repositoryRoot.appendingPathComponent(source)),
                    "Bundled \(resource) must match the verified source"
                )
            }
        }
    }

    func testBundleBuilderIsArtifactOnlyAndHonorsOutputRoot() throws {
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("build-app-bundle.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("APP_BUNDLE_BUILD_ROOT=\"${APP_BUNDLE_BUILD_ROOT:-build}\""))
        XCTAssertTrue(source.contains("APP_DIR=\"$APP_BUNDLE_BUILD_ROOT/$APP_BUNDLE_NAME\""))
        XCTAssertFalse(source.contains("/Applications/PathChanger.app"))
        XCTAssertFalse(source.contains("FlowDeck/DerivedData"))
        XCTAssertFalse(source.contains("/private/tmp"))
        XCTAssertFalse(source.contains("lsregister"))
    }

    func testNoLockPackagingRemains() throws {
        let project = try String(
            contentsOf: repositoryRoot.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        let bundleScript = try String(
            contentsOf: repositoryRoot.appendingPathComponent("build-app-bundle.sh"),
            encoding: .utf8
        )
        XCTAssertFalse(project.contains("requirements-location"), "project.yml must not package a requirements snapshot")
        XCTAssertFalse(bundleScript.contains("requirements-location"), "Bundler must not package a requirements snapshot")
        XCTAssertTrue(bundleScript.contains("location_bridge.py"), "Bundler must still package the persistent bridge script")
    }

    func testPublicDocumentationDescribesFiveModesAndManagedRuntimeTruthfully() throws {
        let root = repositoryRoot
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)

        for mode in ["Teleport", "Jump", "Two-Spot", "Multi-Spot", "Joystick"] {
            XCTAssertTrue(readme.contains(mode), "README must document \(mode)")
        }
        XCTAssertTrue(readme.contains("Not release-ready"))
        XCTAssertFalse(readme.contains("via.placeholder.com"))
        XCTAssertFalse(readme.contains("python3 -m pip install"))
        XCTAssertFalse(readme.contains("iOS 17+"))
    }

    func testDeploymentAndProductTextAvoidsStaleVersionAndPersonalPathClaims() throws {
        let root = repositoryRoot
        let paths = [
            "DEPLOYMENT/README.md",
            "PathChanger/Documentation.docc/PathChanger.md",
            "PathChanger/PathChangerApp.swift",
            "PathChanger/Device/TunneldManager.swift",
            "PathChanger/Device/DeviceManager.swift",
            "PathChanger/Device/DevLocationBridge.swift",
            "PathChanger/UI/ErrorDialogView.swift",
            "PathChanger/UI/OnboardingView.swift",
            "PathChanger/UI/SettingsView.swift",
            "PathChanger/UI/DiagnosticsView.swift",
        ]
        for path in paths {
            let contents = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(contents.contains("iOS 17+"), "Stale version ceiling in \(path)")
            XCTAssertFalse(contents.contains("iOS 17.0 through"), "Stale bounded compatibility range in \(path)")
            XCTAssertFalse(contents.contains("iOS 18+ Limitations"), "Stale future-version warning in \(path)")
            XCTAssertFalse(contents.contains("Use iOS 17.6"), "Stale fixed-version recommendation in \(path)")
            XCTAssertFalse(contents.contains("/Users/shigeo"), "Personal path in \(path)")
        }
    }

}

/// F-07: the managed-runtime rebuild must build into a staging tree, run the
/// six-capability probe against the STAGING python, and promote atomically only
/// after the probe passes — a failed or interrupted install leaves the live
/// runtime untouched. These tests drive `stagedManagedRuntimeRebuild` with a
/// scripted command runner under a temporary runtime root: no venv, no pip, no
/// network, no real managed runtime.
@MainActor
final class ManagedRuntimeStagingTests: XCTestCase {
    private var runtimeRoot: URL!

    private var managedPythonPath: String {
        runtimeRoot
            .appendingPathComponent("runtime/location/bin/python3", isDirectory: false)
            .path
    }

    private var runtimeParent: URL {
        runtimeRoot.appendingPathComponent("runtime", isDirectory: true)
    }

    private var finalRuntime: URL {
        runtimeParent.appendingPathComponent("location", isDirectory: true)
    }

    private var rollbackRuntime: URL {
        runtimeParent.appendingPathComponent("location.rollback", isDirectory: true)
    }

    override func setUp() async throws {
        runtimeRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tmp_rovodev-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let runtimeRoot {
            try? FileManager.default.removeItem(at: runtimeRoot)
        }
        runtimeRoot = nil
    }

    /// A live runtime marker: `location/bin/python3` containing "OLD".
    private func installLiveRuntimeMarker() throws -> URL {
        let bin = finalRuntime.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python3")
        try Data("OLD".utf8).write(to: python)
        return python
    }

    private func livePythonContents() throws -> String {
        try String(contentsOf: finalRuntime.appendingPathComponent("bin/python3"), encoding: .utf8)
    }

    /// Scripted installer commands. The `venv` step materializes the staging
    /// interpreter the promote step moves; `pip` and the `-c` probe are canned.
    /// `failingStep` injects a non-zero/timeout outcome at that step.
    private func installerRunner(
        probeVersion: String = "99.0.0",
        probeCapabilities: [String]? = nil,
        failingStep: String? = nil
    ) -> (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult {
        { _, arguments, _ in
            if arguments.contains("venv") {
                if failingStep == "venv" {
                    return BoundedSeparatedProcessResult(termination: .timedOut, stdout: "", stderr: "")
                }
                guard let stagingPath = arguments.last else {
                    return BoundedSeparatedProcessResult(termination: .exited(2), stdout: "", stderr: "no staging path")
                }
                let stagingBin = URL(fileURLWithPath: stagingPath, isDirectory: true)
                    .appendingPathComponent("bin", isDirectory: true)
                try? FileManager.default.createDirectory(at: stagingBin, withIntermediateDirectories: true)
                _ = FileManager.default.createFile(
                    atPath: stagingBin.appendingPathComponent("python3").path,
                    contents: Data("STAGED".utf8)
                )
                return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "venv created", stderr: "")
            }
            if arguments.contains("pip") {
                if failingStep == "pip" {
                    return BoundedSeparatedProcessResult(termination: .timedOut, stdout: "", stderr: "")
                }
                return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "pip ok", stderr: "")
            }
            // The six-capability probe: arguments are ["-c", script].
            if failingStep == "probe" {
                return BoundedSeparatedProcessResult(
                    termination: .exited(1), stdout: "", stderr: "probe exploded"
                )
            }
            let capabilities = probeCapabilities
                ?? PythonPathResolver.requiredPymobiledevice3Capabilities.sorted()
            let capabilityList = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
            return BoundedSeparatedProcessResult(
                termination: .exited(0),
                stdout: "{\"version\":\"\(probeVersion)\",\"capabilities\":[\(capabilityList)]}",
                // Stderr noise must never contaminate the probe's stdout JSON.
                stderr: "WARNING: interpreter noise"
            )
        }
    }

    private func rebuild(
        runCommand: @escaping (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult
    ) async throws -> String {
        try await DependencyValidator.stagedManagedRuntimeRebuild(
            managedPythonPath: managedPythonPath,
            bootstrapPython: "/nonexistent/bootstrap/python3",
            runCommand: runCommand,
            progress: { _ in }
        )
    }

    /// Happy path: staging builds, probes clean, promotes — the live python becomes
    /// the staged one and the previous runtime survives at `location.rollback`.
    func testSuccessfulRebuildPromotesStagingAndPreservesRollback() async throws {
        _ = try installLiveRuntimeMarker()

        _ = try await rebuild(runCommand: installerRunner())

        XCTAssertEqual(try livePythonContents(), "STAGED",
                       "the staged runtime must replace the live one only after a clean probe")
        XCTAssertEqual(
            try String(contentsOf: rollbackRuntime.appendingPathComponent("bin/python3"), encoding: .utf8),
            "OLD",
            "the previous runtime must be preserved as the rollback"
        )
        let siblings = try FileManager.default.contentsOfDirectory(atPath: runtimeParent.path)
        XCTAssertFalse(siblings.contains { $0.hasPrefix("location.staging-") },
                       "no staging tree may remain after promotion")
    }

    /// A staging runtime missing a required capability never reaches the live path.
    func testProbeMissingCapabilityLeavesLiveRuntimeUntouched() async {
        _ = try? installLiveRuntimeMarker()
        var capabilities = PythonPathResolver.requiredPymobiledevice3Capabilities
        capabilities.remove("preferred_rsd_tunnel")

        do {
            _ = try await rebuild(runCommand: installerRunner(probeCapabilities: Array(capabilities)))
            XCTFail("a probe missing a capability must fail the rebuild")
        } catch {
            // expected
        }

        XCTAssertEqual(try? livePythonContents(), "OLD")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackRuntime.path),
                       "rollback is only created during promotion")
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: runtimeParent.path)) ?? []
        XCTAssertFalse(siblings.contains { $0.hasPrefix("location.staging-") },
                       "the failed staging tree must be removed")
    }

    /// A probe that exits non-zero is an install failure, not a pass.
    func testProbeNonZeroExitLeavesLiveRuntimeUntouched() async {
        _ = try? installLiveRuntimeMarker()

        do {
            _ = try await rebuild(runCommand: installerRunner(failingStep: "probe"))
            XCTFail("a non-zero probe exit must fail the rebuild")
        } catch {
            // expected
        }

        XCTAssertEqual(try? livePythonContents(), "OLD")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackRuntime.path))
    }

    /// An interrupted install (pip step times out — SIGTERM/SIGKILL via the bounded
    /// runner) leaves the prior runtime fully functional and no staging debris.
    func testInterruptedInstallLeavesPriorRuntimeFunctional() async {
        _ = try? installLiveRuntimeMarker()

        do {
            _ = try await rebuild(runCommand: installerRunner(failingStep: "pip"))
            XCTFail("an interrupted install must fail the rebuild")
        } catch {
            // expected
        }

        XCTAssertEqual(try? livePythonContents(), "OLD",
                       "the live runtime must remain exactly as it was")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: managedPythonPath) ||
                      FileManager.default.fileExists(atPath: managedPythonPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackRuntime.path))
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: runtimeParent.path)) ?? []
        XCTAssertFalse(siblings.contains { $0.hasPrefix("location.staging-") },
                       "interrupted staging debris must be cleaned")
    }

    /// PEP 440 pre-release versions above the floor promote cleanly — the old
    /// `int(p)` parse crashed on `12.0rc1`.
    func testStagingProbeAcceptsPreReleaseVersionAboveFloor() async throws {
        _ = try? installLiveRuntimeMarker()

        _ = try await rebuild(runCommand: installerRunner(probeVersion: "12.0rc1"))

        XCTAssertEqual(try? livePythonContents(), "STAGED")
    }

    /// A version below the diagnostic floor fails before promotion even when every
    /// capability is present — defense in depth behind the capability gate.
    func testStagingProbeRejectsVersionBelowFloor() async {
        _ = try? installLiveRuntimeMarker()

        do {
            _ = try await rebuild(runCommand: installerRunner(probeVersion: "11.12.4"))
            XCTFail("a below-floor version must fail the rebuild")
        } catch {
            // expected
        }

        XCTAssertEqual(try? livePythonContents(), "OLD")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackRuntime.path))
    }
}
