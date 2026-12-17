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

    /// P1-2 (owner, 2026-11-30): the managed runtime is built from a committed,
    /// hashed lock under `scripts/`. (Replaces the 2026-10-23 rolling-latest check
    /// that asserted no lock existed.) Stray repo-root copies stay absent so there
    /// is exactly one lock.
    func testLocationLockIsCommittedUnderScriptsOnly() throws {
        for name in ["requirements-location.in", "requirements-location.lock"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent("scripts/\(name)").path),
                "scripts/\(name) must be committed"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent(name).path),
                "\(name) must live only under scripts/"
            )
        }
    }

    func testManagedInstallerUsesTheHashedLock() throws {
        let validatorSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/DependencyValidator.swift"),
            encoding: .utf8
        )
        let resolverSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/PythonPathResolver.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(validatorSource.contains("lockURL: ManagedRuntimeLock.bundledLockURL"), "Installer must build from the bundled lock")
        XCTAssertTrue(validatorSource.contains("bootstrapPythonCandidates"), "Installer must use the resolver's bootstrap candidate policy")
        XCTAssertTrue(resolverSource.contains(".pyenv"), "Bootstrap candidates must prefer a pyenv-managed interpreter")
        XCTAssertTrue(resolverSource.contains("\"--require-hashes\""), "Install arguments must be hash-checked")
        XCTAssertTrue(resolverSource.contains("\"--only-binary\", \":all:\""), "Install arguments must refuse source builds")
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
        try PathChangerTestEnvironment.skipUnlessAppHosted("Checks the resources inside the built PathChanger app.")
        XCTAssertEqual(Bundle.main.bundleIdentifier, PathChangerTestEnvironment.appBundleIdentifier)
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        for relativePath in [
            "location_bridge.py",
            "requirements-location.lock",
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
            ("requirements-location.lock", "scripts/requirements-location.lock")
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

    /// P1-2: the app bundle carries the lock the installer reads. (Replaces the
    /// rolling-latest check that project.yml and the bundler packaged no lock.)
    func testLocationLockIsPackaged() throws {
        let project = try String(
            contentsOf: repositoryRoot.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        let bundleScript = try String(
            contentsOf: repositoryRoot.appendingPathComponent("build-app-bundle.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(project.contains("- path: scripts/requirements-location.lock"), "project.yml must bundle the lock")
        XCTAssertTrue(bundleScript.contains("scripts/requirements-location.lock"), "Bundler must package the lock")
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
            "PathChanger/UI/SettingsPanelSections.swift",
            "PathChanger/UI/DiagnosticsView.swift",
        ]
        // AUDIT-07: any real home path, not one owner's name (synthetic and system names allowed).
        // PR 14 review (BL-028): the allowed name must be the whole account name.
        let homePath = #"/Users/(?!(?:example|test|shared|guest)(?:/|$|[^A-Za-z0-9._-]))[A-Za-z0-9._-]+"#
        func flagsHome(_ text: String) -> Bool {
            text.range(of: homePath, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let users = "/Users/"  // synthetic names, built from pieces so the sensitive-data scan stays clean
        XCTAssertTrue(flagsHome(users + "zqxwvname/Library"), "the guard must catch a real home path")
        XCTAssertTrue(flagsHome(users + "test-zqxwvname/Library"))
        XCTAssertTrue(flagsHome(users + "example.zqxwvname"))
        XCTAssertFalse(flagsHome("/Users/test/Library"))
        XCTAssertFalse(flagsHome("/Users/Shared"))
        for path in paths {
            let contents = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(contents.contains("iOS 17+"), "Stale version ceiling in \(path)")
            XCTAssertFalse(contents.contains("iOS 17.0 through"), "Stale bounded compatibility range in \(path)")
            XCTAssertFalse(contents.contains("iOS 18+ Limitations"), "Stale future-version warning in \(path)")
            XCTAssertFalse(contents.contains("Use iOS 17.6"), "Stale fixed-version recommendation in \(path)")
            XCTAssertFalse(flagsHome(contents), "Personal home path in \(path)")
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
    /// The test lock every staging rebuild reads (P1-2): pymobiledevice3 plus one
    /// transitive dependency, both exact and hashed.
    private static let lockedPymobiledevice3 = "12.3.4"
    private static let testLock = """
    pymobiledevice3==12.3.4 \\
        --hash=sha256:\(String(repeating: "a", count: 64))
    six==1.17.0 --hash=sha256:\(String(repeating: "b", count: 64))
    """
    private static let matchingInventory = ["pymobiledevice3": "12.3.4", "six": "1.17.0", "pip": "25.3"]

    /// Every command the scripted runner received, in order.
    private final class CommandLog {
        var commands: [(executable: String, arguments: [String])] = []
    }

    private enum LockInput {
        case text(String)
        case none
    }

    private var lockPath: String { runtimeRoot.appendingPathComponent("test-requirements.lock").path }

    private func installerRunner(
        probeVersion: String = ManagedRuntimeStagingTests.lockedPymobiledevice3,
        probeCapabilities: [String]? = nil,
        inventory: [String: String] = ManagedRuntimeStagingTests.matchingInventory,
        failingStep: String? = nil,
        log: CommandLog? = nil
    ) -> (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult {
        { executable, arguments, _ in
            log?.commands.append((executable, arguments))
            if arguments == ["-c", ManagedRuntimeLock.installedDistributionsScript] {
                if failingStep == "inventory" {
                    return BoundedSeparatedProcessResult(termination: .exited(0), stdout: "not json", stderr: "")
                }
                let data = (try? JSONSerialization.data(withJSONObject: inventory)) ?? Data()
                return BoundedSeparatedProcessResult(
                    termination: .exited(0), stdout: String(bytes: data, encoding: .utf8) ?? "", stderr: "noise"
                )
            }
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
        lock: LockInput = .text(ManagedRuntimeStagingTests.testLock),
        runCommand: @escaping (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult
    ) async throws -> String {
        var lockURL: URL?
        if case .text(let text) = lock {
            try Data(text.utf8).write(to: URL(fileURLWithPath: lockPath))
            lockURL = URL(fileURLWithPath: lockPath)
        }
        return try await DependencyValidator.stagedManagedRuntimeRebuild(
            managedPythonPath: managedPythonPath,
            bootstrapPython: "/nonexistent/bootstrap/python3",
            lockURL: lockURL,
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

    /// P1-2 (owner condition 2, 2026-11-30): a PEP 440 pre-release ABOVE the lock's
    /// pin is rejected, not promoted. (Replaces the rolling-latest test that promoted
    /// `12.0rc1` because it sat above the floor.) The floor parse must still not
    /// crash on the pre-release, so the rejection names the pin.
    func testStagingProbeRejectsPreReleaseVersionAbovePin() async {
        await assertRejected(runCommand: installerRunner(probeVersion: "12.4.0rc1"), mentioning: "12.4.0rc1")
    }

    /// Owner condition 1: exact name and version of EVERY installed package — a
    /// transitive dependency at another version is rejected.
    func testStagingRejectsTransitiveDependencyAtAnotherVersion() async {
        var inventory = Self.matchingInventory
        inventory["six"] = "1.16.0"
        await assertRejected(runCommand: installerRunner(inventory: inventory), mentioning: "six 1.16.0")
    }

    func testStagingRejectsAPackageThatIsNotInTheLock() async {
        var inventory = Self.matchingInventory
        inventory["pyusb"] = "1.3.1"
        await assertRejected(runCommand: installerRunner(inventory: inventory), mentioning: "pyusb 1.3.1")
    }

    func testStagingRejectsAMissingLockedPackage() async {
        var inventory = Self.matchingInventory
        inventory.removeValue(forKey: "six")
        await assertRejected(runCommand: installerRunner(inventory: inventory), mentioning: "six is missing")
    }

    func testStagingRejectsAnUnreadableInventory() async {
        await assertRejected(runCommand: installerRunner(failingStep: "inventory"), mentioning: "inventory")
    }

    /// pip installs only the hashed lock, wheels only, into the staging python; the
    /// inventory check runs after the probe and before promotion.
    func testStagingInstallsTheHashedLockWheelsOnly() async throws {
        _ = try installLiveRuntimeMarker()
        let log = CommandLog()

        _ = try await rebuild(runCommand: installerRunner(log: log))

        XCTAssertEqual(try livePythonContents(), "STAGED")
        let pip = try XCTUnwrap(log.commands.first { $0.arguments.contains("pip") })
        XCTAssertTrue(pip.executable.hasSuffix("/bin/python3") && pip.executable.contains("location.staging-"), pip.executable)
        XCTAssertEqual(pip.arguments, [
            "-m", "pip", "install", "--isolated", "--disable-pip-version-check", "--no-input",
            "--require-hashes", "--only-binary", ":all:", "-r", lockPath
        ])
        XCTAssertEqual(log.commands.count, 4)
        XCTAssertEqual(log.commands.last?.arguments, ["-c", ManagedRuntimeLock.installedDistributionsScript])
    }

    /// A missing or invalid lock is refused before any command runs.
    func testStagingWithoutALockRunsNoCommand() async {
        let log = CommandLog()
        await assertRejected(lock: .none, runCommand: installerRunner(log: log), mentioning: "lock")
        XCTAssertTrue(log.commands.isEmpty, "\(log.commands)")
    }

    func testStagingWithAnInvalidLockRunsNoCommand() async {
        let log = CommandLog()
        await assertRejected(
            lock: .text("pymobiledevice3>=12.3.4"), runCommand: installerRunner(log: log), mentioning: "lock"
        )
        XCTAssertTrue(log.commands.isEmpty, "\(log.commands)")
    }

    /// Every rejection leaves the live runtime exactly as it was, with no rollback
    /// and no staging debris.
    private func assertRejected(
        lock: LockInput = .text(ManagedRuntimeStagingTests.testLock),
        runCommand: @escaping (String, [String], TimeInterval) async -> BoundedSeparatedProcessResult,
        mentioning expected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        _ = try? installLiveRuntimeMarker()
        do {
            _ = try await rebuild(lock: lock, runCommand: runCommand)
            XCTFail("the rebuild must be rejected", file: file, line: line)
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains(expected),
                "\(error.localizedDescription) should mention \(expected)", file: file, line: line
            )
        }
        XCTAssertEqual(try? livePythonContents(), "OLD", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackRuntime.path), file: file, line: line)
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: runtimeParent.path)) ?? []
        XCTAssertFalse(siblings.contains { $0.hasPrefix("location.staging-") }, file: file, line: line)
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

/// P1-3: size rules are judged by `scripts/lint_ratchet.py` against
/// `.swiftlint-size-ratchet.json`, because SwiftLint's baseline matches on reason
/// text and size-rule reasons embed the measured value. Each test builds a
/// throwaway git repository and feeds the script a synthetic SwiftLint JSON report.
final class LintSizeRatchetTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var workDirectory: URL!
    private var baseSHA = ""
    private var repo: URL { workDirectory.appendingPathComponent("repo", isDirectory: true) }

    override func setUpWithError() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pathchanger-lint-ratchet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try write("A.swift", "func a() {\n}\nfunc b() {\n}\n")
        try write(".swiftlint-baseline.json", "[]\n")
        try writeRatchet([entry("file_length", "A.swift", nil, 1300)])
        try git("init", "-q")
        try commitAll("base")
        baseSHA = try git("rev-parse", "HEAD")
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
    }

    // (a) growth fails
    func testGrowthOfARecordedFileFails() throws {
        let result = try check([violation("file_length", "A.swift", value: 1301)])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("GREW: file_length A.swift measures 1301, recorded max 1300"), result.output)
    }

    // (b) a new oversized file fails
    func testANewOversizedFileFails() throws {
        try write("B.swift", "func c() {\n}\n")
        let result = try check([violation("file_length", "A.swift", value: 1300), violation("file_length", "B.swift", value: 1201)])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("NEW size violation: file_length B.swift measures 1201"), result.output)
    }

    // (c) the same or a smaller size passes
    func testTheSameOrASmallerSizePasses() throws {
        let same = try check([violation("file_length", "A.swift", value: 1300)])
        XCTAssertEqual(same.status, 0, same.output)
        XCTAssertTrue(same.output.contains("lint: passed"), same.output)
        let smaller = try check([violation("file_length", "A.swift", value: 1250)])
        XCTAssertEqual(smaller.status, 0, smaller.output)
        XCTAssertTrue(smaller.output.contains("can tighten: file_length A.swift measures 1250, recorded max 1300"), smaller.output)
    }

    // (d) a new ordinary violation fails
    func testANewOrdinaryViolationFails() throws {
        var ordinary = violation("trailing_comma", "A.swift", value: 0)
        ordinary["reason"] = "Collection literals should not have trailing commas"
        let result = try check([violation("file_length", "A.swift", value: 1300), ordinary])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("NEW violation (not in .swiftlint-baseline.json): A.swift:1 trailing_comma"), result.output)
    }

    // (e) a raised limit not in its own commit is reported and fails
    func testARaiseCommittedWithCodeFails() throws {
        try write("A.swift", "func a() {\n    let grown = 1\n}\nfunc b() {\n}\n")
        try writeRatchet([entry("file_length", "A.swift", nil, 1310)])
        try commitAll("Grow A.swift to 1310 lines")
        let result = try check([violation("file_length", "A.swift", value: 1310)])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("MIXED commit"), result.output)
        XCTAssertTrue(result.output.contains("also changes A.swift"), result.output)
    }

    func testAnUncommittedRaiseFails() throws {
        try writeRatchet([entry("file_length", "A.swift", nil, 1310)])
        let result = try check([violation("file_length", "A.swift", value: 1310)])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("UNCOMMITTED raise: file_length A.swift 1300 -> 1310"), result.output)
    }

    func testARaiseWhoseMessageOmitsTheNewNumberFails() throws {
        try writeRatchet([entry("file_length", "A.swift", nil, 1310)])
        try commitAll("Raise the A.swift limit for the new importer")
        let result = try check([violation("file_length", "A.swift", value: 1310)])
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("UNNAMED raise"), result.output)
    }

    func testARaiseInItsOwnNamedCommitPassesAndIsPrinted() throws {
        try writeRatchet([entry("file_length", "A.swift", nil, 1310)])
        try commitAll("Raise A.swift file_length to 1310: the importer cannot be split yet")
        let result = try check([violation("file_length", "A.swift", value: 1310)])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("INCREASE vs \(baseSHA): file_length A.swift 1300 -> 1310"), result.output)
    }

    func testAMergeMayCarryAParentsValuesButNotRaiseAboveThem() throws {
        try git("checkout", "-q", "-b", "side")
        try writeRatchet([entry("file_length", "A.swift", nil, 1310)])
        try commitAll("Raise A.swift file_length to 1310: side branch needs it")
        try git("checkout", "-q", "main")
        try write("B.swift", "func c() {\n}\n")
        try commitAll("Add B.swift")
        try git("merge", "-q", "--no-ff", "--no-edit", "side")
        let carried = try check([violation("file_length", "A.swift", value: 1310)])
        XCTAssertEqual(carried.status, 0, carried.output)
        try git("reset", "-q", "--hard", "HEAD~1")
        try git("merge", "-q", "--no-ff", "--no-commit", "side")
        try writeRatchet([entry("file_length", "A.swift", nil, 1320)])
        try git("add", "-A")
        try git("commit", "-q", "--no-edit")
        let raised = try check([violation("file_length", "A.swift", value: 1320)])
        XCTAssertEqual(raised.status, 1, raised.output)
        XCTAssertTrue(raised.output.contains("raises ratchet limits above every parent (file_length A.swift -> 1320)"), raised.output)
    }

    func testLoweringALimitAlongsideCodeIsAllowed() throws {
        try write("A.swift", "func a() {\n}\n")
        try writeRatchet([entry("file_length", "A.swift", nil, 1290)])
        try commitAll("Shrink A.swift")
        let result = try check([violation("file_length", "A.swift", value: 1290)])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("lint: no ratchet increases vs \(baseSHA)"), result.output)
    }

    func testFunctionRulesAreKeyedByTheirDeclarationLine() throws {
        try writeRatchet([
            entry("file_length", "A.swift", nil, 1300),
            entry("function_body_length", "A.swift", "func a() {", 230)
        ])
        try commitAll("Record func a")
        let base = try git("rev-parse", "HEAD")
        let grown = try check([violation("function_body_length", "A.swift", line: 1, value: 231)], base: base)
        XCTAssertEqual(grown.status, 1, grown.output)
        XCTAssertTrue(grown.output.contains("GREW: function_body_length A.swift [func a() {] measures 231, recorded max 230"), grown.output)
        let other = try check([violation("function_body_length", "A.swift", line: 3, value: 151)], base: base)
        XCTAssertEqual(other.status, 1, other.output)
        XCTAssertTrue(other.output.contains("NEW size violation: function_body_length A.swift [func b() {] measures 151"), other.output)
    }

    func testDuplicateSymbolsAreComparedLargestFirst() throws {
        try write("A.swift", "init() {\n}\ninit() {\n}\n")
        try writeRatchet([
            entry("file_length", "A.swift", nil, 1300),
            entry("cyclomatic_complexity", "A.swift", "init() {", 14),
            entry("cyclomatic_complexity", "A.swift", "init() {", 12)
        ])
        try commitAll("Record two inits")
        let base = try git("rev-parse", "HEAD")
        let fine = try check([violation("cyclomatic_complexity", "A.swift", line: 3, value: 12), violation("cyclomatic_complexity", "A.swift", line: 1, value: 14)], base: base)
        XCTAssertEqual(fine.status, 0, fine.output)
        let grown = try check([violation("cyclomatic_complexity", "A.swift", line: 3, value: 13), violation("cyclomatic_complexity", "A.swift", line: 1, value: 14)], base: base)
        XCTAssertEqual(grown.status, 1, grown.output)
        XCTAssertTrue(grown.output.contains("measures 13, recorded max 12"), grown.output)
    }

    func testTightenLowersAndRemovesButNeverRaises() throws {
        try writeRatchet([
            entry("file_length", "A.swift", nil, 1300),
            entry("function_body_length", "A.swift", "func a() {", 230),
            entry("function_body_length", "A.swift", "func b() {", 160)
        ])
        let result = try ratchet("tighten", [violation("file_length", "A.swift", value: 1250), violation("function_body_length", "A.swift", line: 1, value: 240)])
        XCTAssertEqual(result.status, 0, result.output)
        let data = try Data(contentsOf: repo.appendingPathComponent(".swiftlint-size-ratchet.json"))
        let entries = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["entries"] as? [[String: Any]])
        let summary = entries.map { "\($0["rule"]!) \($0["symbol"] is NSNull ? "-" : "\($0["symbol"]!)") \($0["max"]!)" }
        XCTAssertEqual(summary, ["file_length - 1250", "function_body_length func a() { 230"], result.output)
    }

    func testInputErrorsFailClosed() throws {
        let unknownBase = try check([violation("file_length", "A.swift", value: 1300)], base: "no-such-ref")
        XCTAssertEqual(unknownBase.status, 2, unknownBase.output)
        var noNumber = violation("file_length", "A.swift", value: 0)
        noNumber["reason"] = "File is too long"
        let unreadable = try check([noNumber])
        XCTAssertEqual(unreadable.status, 2, unreadable.output)
        let report = workDirectory.appendingPathComponent("garbage.json")
        try Data("not json".utf8).write(to: report)
        let garbage = try run(python, ["-B", script, "check", "--repo", repo.path, "--violations", report.path, "--base-ref", baseSHA])
        XCTAssertEqual(garbage.status, 2, garbage.output)
        try write(".swiftlint-baseline.json", #"[{"violation":{"ruleIdentifier":"file_length"},"text":"}"}]"#)
        let hidden = try check([violation("file_length", "A.swift", value: 1300)])
        XCTAssertEqual(hidden.status, 2, hidden.output)
        XCTAssertTrue(hidden.output.contains("size-rule entries"), hidden.output)
    }

    func testSkippingTheBaseIsExplicitAndSaysSo() throws {
        let result = try ratchet("check", [violation("file_length", "A.swift", value: 1300)], ["--no-base"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("base comparison skipped"), result.output)
    }

    func testRepositoryRunsTheRatchetInCI() throws {
        let lint = try String(contentsOf: repositoryRoot.appendingPathComponent("scripts/lint.sh"), encoding: .utf8)
        XCTAssertTrue(lint.contains("set -euo pipefail"))
        XCTAssertTrue(lint.contains("scripts/lint_ratchet.py"))
        XCTAssertTrue(lint.contains("--tighten"))
        let workflow = try String(contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/ci.yml"), encoding: .utf8)
        XCTAssertTrue(workflow.contains("scripts/lint.sh --base-ref \"$LINT_BASE_REF\""), "CI must lint through scripts/lint.sh against the base")
        XCTAssertFalse(workflow.contains("swiftlint lint"), "CI must not run SwiftLint around the ratchet")
        let sizeRules: Set<String> = ["file_length", "type_body_length", "function_body_length", "cyclomatic_complexity", "function_parameter_count"]
        let baseline = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: repositoryRoot.appendingPathComponent(".swiftlint-baseline.json"))) as? [[String: Any]])
        XCTAssertFalse(baseline.isEmpty)
        let hidden = baseline.filter { sizeRules.contains((($0["violation"] as? [String: Any])?["ruleIdentifier"] as? String) ?? "") }
        XCTAssertTrue(hidden.isEmpty, "size rules belong in the ratchet, not the baseline")
        let ratchetFile = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: repositoryRoot.appendingPathComponent(".swiftlint-size-ratchet.json"))) as? [String: Any])
        XCTAssertEqual(ratchetFile["version"] as? Int, 1)
        let entries = try XCTUnwrap(ratchetFile["entries"] as? [[String: Any]])
        XCTAssertFalse(entries.isEmpty)
        XCTAssertTrue(entries.allSatisfy { sizeRules.contains(($0["rule"] as? String) ?? "") })
    }

    // MARK: - Helpers

    private var python: String { "/usr/bin/python3" }
    private var script: String { repositoryRoot.appendingPathComponent("scripts/lint_ratchet.py").path }

    private func check(_ violations: [[String: Any]], base: String? = nil) throws -> (status: Int32, output: String) {
        try ratchet("check", violations, ["--base-ref", base ?? baseSHA])
    }

    private func ratchet(_ command: String, _ violations: [[String: Any]], _ extra: [String] = []) throws -> (status: Int32, output: String) {
        let report = workDirectory.appendingPathComponent("report-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: violations).write(to: report)
        return try run(python, ["-B", script, command, "--repo", repo.path, "--violations", report.path] + extra)
    }

    private func violation(_ rule: String, _ file: String, line: Int = 1, value: Int) -> [String: Any] {
        [
            "rule_id": rule, "file": repo.appendingPathComponent(file).path, "line": line, "character": 1,
            "severity": "Error", "type": rule, "reason": "Limit exceeded: currently \(value)"
        ]
    }

    private func entry(_ rule: String, _ file: String, _ symbol: String?, _ maximum: Int) -> [String: Any] {
        ["rule": rule, "file": file, "symbol": symbol.map { $0 as Any } ?? NSNull(), "max": maximum]
    }

    private func writeRatchet(_ entries: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": entries], options: [.sortedKeys])
        try data.write(to: repo.appendingPathComponent(".swiftlint-size-ratchet.json"))
    }

    private func write(_ name: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: repo.appendingPathComponent(name))
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = try run("/usr/bin/git", [
            "-C", repo.path, "-c", "user.name=Ratchet Test", "-c", "user.email=ratchet@example.com",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main"
        ] + arguments)
        XCTAssertEqual(result.status, 0, "git \(arguments) failed: \(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commitAll(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }

    /// Output goes through a file, not a pipe, so these tests add no pipe descriptors.
    private func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let outputURL = workDirectory.appendingPathComponent("output-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outputURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        do {
            try TestProcessWatchdog.run(process, label: "run")
        } catch {
            try? handle.close()
            throw error
        }
        TestProcessWatchdog.waitUntilExit(process)
        try handle.close()
        return (process.terminationStatus, try String(contentsOf: outputURL, encoding: .utf8))
    }
}

/// AUD2-1: the app reads every string through `Bundle.main`, so the bundler must
/// put the compiled `en.lproj` and `ja.lproj` into `Contents/Resources` (where the
/// Xcode wrapper puts them). These tests run `scripts/bundle-localizations.sh`
/// against a fixture SwiftPM resource bundle; they never run the bundler.
final class BundleLocalizationsTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var workRoot: URL!
    private var binPath: URL { workRoot.appendingPathComponent("bin", isDirectory: true) }
    private var resourcesDir: URL { workRoot.appendingPathComponent("PathChanger.app/Contents/Resources", isDirectory: true) }

    override func setUpWithError() throws {
        workRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tmp_rovodev-localizations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workRoot {
            try? FileManager.default.removeItem(at: workRoot)
        }
        workRoot = nil
    }

    private enum Layout {
        /// `PathChanger_PathChanger.bundle/<lang>.lproj`
        case flat
        /// `PathChanger_PathChanger.bundle/Contents/Resources/<lang>.lproj`
        case deep
    }

    /// Builds a fixture resource bundle from the committed source tables.
    /// `overrides` replaces a language's table text; a missing language is left out.
    private func makeResourceBundle(
        layout: Layout,
        languages: [String] = ["en", "ja"],
        overrides: [String: String] = [:]
    ) throws {
        var root = binPath.appendingPathComponent("PathChanger_PathChanger.bundle", isDirectory: true)
        if layout == .deep {
            root = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        }
        for language in languages {
            let lproj = root.appendingPathComponent("\(language).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            let destination = lproj.appendingPathComponent("Localizable.strings")
            if let text = overrides[language] {
                try Data(text.utf8).write(to: destination)
            } else {
                try FileManager.default.copyItem(at: sourceTable(language), to: destination)
            }
        }
    }

    private func sourceTable(_ language: String) -> URL {
        repositoryRoot.appendingPathComponent("PathChanger/Resources/\(language).lproj/Localizable.strings")
    }

    private func runScript() throws -> (status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            repositoryRoot.appendingPathComponent("scripts/bundle-localizations.sh").path,
            binPath.path,
            resourcesDir.path
        ]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        let errorOutput = try TestProcessWatchdog.runCapturingStandardError(process, label: "runScript")
        return (process.terminationStatus, errorOutput)
    }

    private func table(at url: URL) -> [String: String]? {
        NSDictionary(contentsOf: url) as? [String: String]
    }

    private func bundledTable(_ language: String) -> URL {
        resourcesDir.appendingPathComponent("\(language).lproj/Localizable.strings")
    }

    private func assertBothLocalizationsCopied(_ layout: Layout, file: StaticString = #filePath, line: UInt = #line) throws {
        try makeResourceBundle(layout: layout)
        let result = try runScript()
        XCTAssertEqual(result.status, 0, "\(layout): \(result.stderr)", file: file, line: line)
        for language in ["en", "ja"] {
            let bundled = table(at: bundledTable(language))
            XCTAssertNotNil(bundled, "\(layout): Contents/Resources/\(language).lproj/Localizable.strings", file: file, line: line)
            XCTAssertEqual(bundled, table(at: sourceTable(language)), "\(layout): \(language) table copied whole", file: file, line: line)
        }
        XCTAssertEqual(table(at: bundledTable("ja"))?["settings.title"], "設定", "\(layout): a ja string resolves", file: file, line: line)
        XCTAssertEqual(table(at: bundledTable("en"))?["settings.title"], "Settings", "\(layout): an en string resolves", file: file, line: line)
    }

    func testCopiesBothCompiledLocalizationsFromAFlatResourceBundle() throws {
        try assertBothLocalizationsCopied(.flat)
    }

    func testCopiesBothCompiledLocalizationsFromADeepResourceBundle() throws {
        try assertBothLocalizationsCopied(.deep)
    }

    func testFailsClosedWhenJapaneseIsMissing() throws {
        try makeResourceBundle(layout: .flat, languages: ["en"])
        let result = try runScript()
        XCTAssertNotEqual(result.status, 0, "a bundle without ja must fail")
        XCTAssertTrue(result.stderr.contains("ja.lproj"), "the error names the missing table: \(result.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resourcesDir.appendingPathComponent("en.lproj").path),
                       "nothing is copied when any table is missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resourcesDir.appendingPathComponent("ja.lproj").path))
    }

    func testFailsClosedWhenEnglishIsMissing() throws {
        try makeResourceBundle(layout: .deep, languages: ["ja"])
        let result = try runScript()
        XCTAssertNotEqual(result.status, 0, "a bundle without en must fail")
        XCTAssertTrue(result.stderr.contains("en.lproj"), result.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resourcesDir.appendingPathComponent("ja.lproj").path))
    }

    func testFailsClosedOnAMalformedTable() throws {
        try makeResourceBundle(layout: .flat, overrides: ["ja": "\"settings.title\" = ;\n"])
        let result = try runScript()
        XCTAssertNotEqual(result.status, 0, "a table plutil rejects must fail")
        XCTAssertTrue(result.stderr.contains("ja.lproj"), result.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resourcesDir.appendingPathComponent("en.lproj").path))
    }

    /// The bundler calls the step before signing, with no `|| true`, under `set -euo pipefail`.
    func testBundlerCopiesLocalizationsBeforeSigning() throws {
        let source = try String(contentsOf: repositoryRoot.appendingPathComponent("build-app-bundle.sh"), encoding: .utf8)
        XCTAssertTrue(source.contains("set -euo pipefail"))
        let call = "bash scripts/bundle-localizations.sh \"$BUILD_BIN_PATH\" \"$RESOURCES_DIR\""
        let callLines = source.components(separatedBy: "\n").filter { $0.contains(call) }
        XCTAssertEqual(callLines.count, 1, "the bundler runs the localization step once")
        XCTAssertFalse(callLines.first?.contains("|| true") ?? true, "a localization failure must stop the bundle")
        guard let callRange = source.range(of: call), let signRange = source.range(of: "Step 8: Code signing") else {
            return XCTFail("localization call or signing step missing")
        }
        XCTAssertLessThan(callRange.lowerBound, signRange.lowerBound, "localizations are copied before the bundle is signed")
    }
}
