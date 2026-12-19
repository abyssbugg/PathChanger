import CryptoKit
import XCTest
@testable import PathChanger

@MainActor
final class PersistentBridgeLifecycleTests: XCTestCase {
    func testRequestGateRejectsOverlapAndWrongIdentity() throws {
        var gate = PersistentBridgeRequestGate()
        let first = UUID()
        let second = UUID()

        try gate.begin(requestID: first, generation: 7)
        XCTAssertThrowsError(try gate.begin(requestID: second, generation: 7)) { error in
            XCTAssertEqual(error as? PersistentLocationBridge.PersistentBridgeError, .requestInProgress)
        }
        XCTAssertFalse(gate.accepts(requestID: second, generation: 7))
        XCTAssertFalse(gate.accepts(requestID: first, generation: 8))
        XCTAssertTrue(gate.accepts(requestID: first, generation: 7))
        gate.finish(requestID: first, generation: 7)
        XCTAssertNoThrow(try gate.begin(requestID: second, generation: 8))
    }

    // MARK: - The live wait, termination and relaunch path (managed helper socket)
    //
    // The bridge talks to the managed helper over its authenticated socket; the old stdio
    // cleanup()/waitForReady() path was removed (P2-4). These tests drive the real bridge and
    // controller against a local fake helper (no device, no tunnel): a command waiting for
    // the slot is cancelled, the helper dies under the command in flight, and the next
    // start launches a new helper that answers.

    /// A local stand-in for `scripts/location_bridge.py`: the same launch arguments, record
    /// and authenticated NDJSON socket protocol, answering only `ping` and `quit`. With a
    /// `hold-next-command` file in its directory it keeps the next command unanswered
    /// (writing `holding`) until a `die` file appears, then exits at once without replying
    /// or cleaning up, as a crashed helper would. Every command received is appended to
    /// `commands.log`.
    private static let fakeHelperSource = #"""
    import asyncio, hashlib, hmac, json, os, sys, uuid

    def argument(name):
        return sys.argv[sys.argv.index(name) + 1]

    socket_path = argument("--socket")
    record_path = argument("--record-file")
    with open(argument("--token-file"), encoding="utf-8") as source:
        token = source.read().strip()
    base = os.path.dirname(socket_path)
    helper_id = str(uuid.uuid4())

    def sha256(path):
        with open(path, "rb") as source:
            return hashlib.sha256(source.read()).hexdigest()

    def note(cmd):
        with open(os.path.join(base, "commands.log"), "a", encoding="utf-8") as log:
            log.write(f"{helper_id} {cmd}\n")

    async def client(reader, writer):
        while True:
            line = await reader.readline()
            if not line:
                break
            request = json.loads(line.decode())
            if not hmac.compare_digest(str(request.get("auth_token", "")), token):
                response = {"success": False, "error": "Invalid helper authentication", "code": "UNAUTHORIZED"}
            else:
                cmd = request.get("cmd")
                note(cmd)
                hold = os.path.join(base, "hold-next-command")
                if os.path.exists(hold):
                    os.unlink(hold)
                    open(os.path.join(base, "holding"), "w").close()
                    while not os.path.exists(os.path.join(base, "die")):
                        await asyncio.sleep(0.02)
                    os._exit(3)
                response = {"success": True, "message": "pong"}
            for key in ("request_id", "session_generation"):
                if key in request:
                    response[key] = request[key]
            response["helper_id"] = helper_id
            writer.write((json.dumps(response) + "\n").encode())
            await writer.drain()
            if request.get("cmd") == "quit" and response["success"]:
                for path in (record_path, socket_path):
                    try:
                        os.unlink(path)
                    except FileNotFoundError:
                        pass
                os._exit(0)
        writer.close()

    async def main():
        server = await asyncio.start_unix_server(client, path=socket_path)
        os.chmod(socket_path, 0o600)
        record = {
            "protocol_version": 1, "helper_id": helper_id, "pid": os.getpid(),
            "socket_path": socket_path,
            "python_path": os.path.realpath(sys.executable), "python_sha256": sha256(sys.executable),
            "bridge_path": os.path.realpath(__file__), "bridge_sha256": sha256(__file__),
            "token_sha256": hashlib.sha256(token.encode()).hexdigest(),
            "active_sessions": [], "recent_results": [],
        }
        temporary = record_path + ".tmp"
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as destination:
            json.dump(record, destination)
        os.replace(temporary, record_path)
        async with server:
            await asyncio.Event().wait()

    asyncio.run(main())
    """#

    private struct FakeHelper {
        let root: URL
        let scriptDirectory: URL
        let controller: ManagedLocationHelperController
        let bridge: PersistentLocationBridge

        func touch(_ name: String) {
            FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: nil)
        }

        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
        }

        /// The commands each helper received, oldest first: (helper ID, command).
        func commands() -> [(helperID: String, cmd: String)] {
            let log = (try? String(contentsOf: root.appendingPathComponent("commands.log"), encoding: .utf8)) ?? ""
            return log.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ")
                guard parts.count == 2 else { return nil }
                return (String(parts[0]), String(parts[1]))
            }
        }

        func waitFor(_ name: String, seconds: Double = 10) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if exists(name) { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return exists(name)
        }
    }

    private func makeFakeHelper(_ label: String) throws -> FakeHelper {
        try PathChangerTestEnvironment.skipUnlessManagedRuntimeTestsEnabled()
        // A short /private/tmp path: a Unix socket path is limited to 104 bytes.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("pathchanger-\(label)-\(UUID().uuidString.prefix(8))")
        let paths = ManagedLocationHelperPaths(baseDirectory: root)
        _ = try paths.prepare()
        // The script lives outside /private: Foundation's symlink resolution drops the
        // /private prefix that Python's realpath keeps, so a script there would fail the
        // controller's bridge_path adoption check.
        let scriptDirectory = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("PathChangerTests-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptDirectory, withIntermediateDirectories: true)
        let script = scriptDirectory.appendingPathComponent("fake_helper.py")
        try Data(Self.fakeHelperSource.utf8).write(to: script)
        let controller = ManagedLocationHelperController(
            paths: paths,
            pythonPath: PythonPathResolver.managedPythonPath,
            bridgePath: script.path
        )
        return FakeHelper(
            root: root, scriptDirectory: scriptDirectory, controller: controller,
            bridge: PersistentLocationBridge(helperController: controller)
        )
    }

    private func tearDown(_ helper: FakeHelper) async {
        helper.touch("die")
        try? await helper.controller.shutdown()
        // A helper still holding a command exits on `die`; give it a moment, then remove
        // its directory (and with it any record or socket a crashed helper left).
        try? await Task.sleep(nanoseconds: 100_000_000)
        try? FileManager.default.removeItem(at: helper.root)
        try? FileManager.default.removeItem(at: helper.scriptDirectory)
    }

    func testACommandWaitingBehindAnotherIsCancelledOnceAndNeverSent() async throws {
        let helper = try makeFakeHelper("wait-cancel")
        do {
            try await helper.bridge.start()
            helper.touch("hold-next-command")
            let inFlight = Task { @MainActor () -> Result<Bool, Error> in
                do { return .success(try await helper.bridge.ping()) } catch { return .failure(error) }
            }
            let held = await helper.waitFor("holding")
            XCTAssertTrue(held, "the helper holds the first command")
            let sentBefore = helper.commands().count

            var waiterOutcomes: [Result<Bool, Error>] = []
            let waiting = Task { @MainActor () -> Result<Bool, Error> in
                do { return .success(try await helper.bridge.ping()) } catch { return .failure(error) }
            }
            for _ in 0..<20 { await Task.yield() }
            waiting.cancel()
            waiterOutcomes.append(await waiting.value)
            try? await Task.sleep(nanoseconds: 100_000_000)

            XCTAssertEqual(waiterOutcomes.count, 1)
            guard case .failure(let error) = waiterOutcomes[0] else {
                return XCTFail("a command cancelled while it waits must not run")
            }
            XCTAssertTrue(error is CancellationError, "resumed with cancellation, got \(error)")
            XCTAssertEqual(helper.commands().count, sentBefore, "the cancelled command never reached the helper")

            helper.touch("die")
            if case .success = await inFlight.value { XCTFail("the held command fails when its helper dies") }
        } catch {
            await tearDown(helper)
            throw error
        }
        await tearDown(helper)
    }

    func testTheHelperDyingUnderACommandFailsItOnceAndTheNextStartLaunchesANewHelper() async throws {
        let helper = try makeFakeHelper("helper-death")
        do {
            try await helper.bridge.start()
            let firstHelper = try XCTUnwrap(helper.bridge.adoptedHelperID)
            let firstPing = try await helper.bridge.ping()
            XCTAssertTrue(firstPing)

            helper.touch("hold-next-command")
            var outcomes: [Result<Bool, Error>] = []
            let inFlight = Task { @MainActor () -> Result<Bool, Error> in
                do { return .success(try await helper.bridge.ping()) } catch { return .failure(error) }
            }
            let held = await helper.waitFor("holding")
            XCTAssertTrue(held, "the helper holds the command")
            XCTAssertTrue(helper.bridge.isRunning)

            helper.touch("die")
            outcomes.append(await inFlight.value)
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(outcomes.count, 1)
            guard case .failure(let error) = outcomes[0] else {
                return XCTFail("the command in flight fails when its helper dies")
            }
            XCTAssertNotNil(error as? PersistentLocationBridge.PersistentBridgeError, "\(error)")
            XCTAssertFalse(helper.bridge.isRunning, "the dead helper's state is cleared")
            XCTAssertNil(helper.bridge.adoptedHelperID)

            // The next generation: a new helper, which answers.
            try FileManager.default.removeItem(at: helper.root.appendingPathComponent("die"))
            try await helper.bridge.start()
            XCTAssertTrue(helper.bridge.isRunning)
            let secondHelper = try XCTUnwrap(helper.bridge.adoptedHelperID)
            XCTAssertNotEqual(secondHelper, firstHelper, "a new helper was launched")
            let secondPing = try await helper.bridge.ping()
            XCTAssertTrue(secondPing, "the new generation answers")
            XCTAssertEqual(helper.commands().last?.helperID, secondHelper.uuidString.lowercased())
        } catch {
            await tearDown(helper)
            throw error
        }
        await tearDown(helper)
    }

    /// Source-shape check of scripts/location_bridge.py (it reads the text, runs nothing).
    func testSourceShapeBridgeScriptWakesAPendingStdinReadOnShutdown() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("scripts/location_bridge.py"),
            encoding: .utf8
        )

        XCTAssertFalse(source.contains("run_in_executor(None, sys.stdin.readline)"))
        XCTAssertTrue(source.contains("_shutdown_event"))
        XCTAssertTrue(source.contains("connect_read_pipe"))
        XCTAssertTrue(source.contains("return_when=asyncio.FIRST_COMPLETED"))
        XCTAssertTrue(source.contains("read_task.cancel()"))
    }
}

/// P2-1 follow-up: the app deletes a dead helper's helper.json only under the same
/// helper.json.lock the helper's writers take, re-checking the record under the lock, so
/// a successor's publish can never land between the check and the delete.
@MainActor
final class HelperRecordLockTests: XCTestCase {
    private final class LockProbingFileManager: FileManager {
        var lockPath = ""
        private(set) var removalsUnderLock: [String: Bool] = [:]

        override func removeItem(at url: URL) throws {
            removalsUnderLock[url.lastPathComponent] = Self.lockIsHeld(lockPath)
            try super.removeItem(at: url)
        }

        static func lockIsHeld(_ path: String) -> Bool {
            let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                flock(descriptor, LOCK_UN)
                return false
            }
            return errno == EWOULDBLOCK
        }
    }

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pathchanger-record-lock-\(UUID().uuidString.prefix(8))")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeController(_ fileManager: FileManager = .default) throws
        -> (ManagedLocationHelperController, ManagedLocationHelperPaths) {
        let paths = ManagedLocationHelperPaths(baseDirectory: root)
        _ = try paths.prepare()
        let controller = ManagedLocationHelperController(
            paths: paths, pythonPath: "/usr/bin/false", bridgePath: "/dev/null", fileManager: fileManager
        )
        return (controller, paths)
    }

    private func deadPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    @discardableResult
    private func writeRecord(_ paths: ManagedLocationHelperPaths, pid: Int32) throws -> ManagedLocationHelperRecord {
        let record = ManagedLocationHelperRecord(
            protocolVersion: 1, helperID: UUID(), pid: pid, socketPath: paths.socketURL.path,
            pythonPath: "/usr/bin/false", pythonSHA256: "0", bridgePath: "/dev/null", bridgeSHA256: "0",
            tokenSHA256: "0", activeSessions: []
        )
        try JSONEncoder().encode(record).write(to: paths.recordURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.recordURL.path)
        return record
    }

    func testRemovingADeadHelpersRecordHoldsTheRecordLock() throws {
        let fileManager = LockProbingFileManager()
        let (controller, paths) = try makeController(fileManager)
        fileManager.lockPath = paths.recordURL.path + ".lock"
        let stale = try writeRecord(paths, pid: try deadPID())

        try controller.removeStaleArtifacts(ifRecordStillNames: stale)

        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.recordURL.path), "the dead helper's record stayed")
        XCTAssertEqual(fileManager.removalsUnderLock["helper.json"], true, "helper.json was deleted without the record lock")
    }

    func testASocketWithNoRecordIsNeverDeleted() throws {
        let (_, paths) = try makeController()
        // A successor that has bound but whose record this cleanup cannot see is not
        // a dead helper's: with no record naming anyone, nothing is deleted.
        try Data().write(to: paths.socketURL)

        try ManagedLocationHelperController.removeArtifactsUnderRecordLock(
            paths: paths, fileManager: .default
        ) { _ in true }

        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.socketURL.path), "a socket with no record was deleted")
    }

    func testTheSocketIsDeletedUnderTheLockOnlyWithTheRecordThatNamesIt() throws {
        let fileManager = LockProbingFileManager()
        let (controller, paths) = try makeController(fileManager)
        fileManager.lockPath = paths.recordURL.path + ".lock"
        let stale = try writeRecord(paths, pid: try deadPID())
        try Data().write(to: paths.socketURL)

        try controller.removeStaleArtifacts(ifRecordStillNames: stale)

        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketURL.path), "the dead helper's socket stayed")
        XCTAssertEqual(fileManager.removalsUnderLock[paths.socketURL.lastPathComponent], true,
                       "the socket was deleted without the record lock")
    }

    func testASuccessorsRecordIsNeverRemoved() throws {
        let (controller, paths) = try makeController()
        let stale = try writeRecord(paths, pid: try deadPID())
        let successor = try writeRecord(paths, pid: getpid())

        try controller.removeStaleArtifacts(ifRecordStillNames: stale)

        XCTAssertEqual(try controller.currentRecord(), successor, "a successor's record was removed")
    }

    func testTheRecordLockNeverFollowsASymlink() throws {
        let (controller, paths) = try makeController()
        let stale = try writeRecord(paths, pid: try deadPID())
        let target = root.appendingPathComponent("lock-target")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(
            atPath: paths.recordURL.path + ".lock", withDestinationPath: target.path
        )

        XCTAssertThrowsError(try controller.removeStaleArtifacts(ifRecordStillNames: stale))

        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.recordURL.path), "deleted through a symlinked lock")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep")
    }

    /// Every delete of the record goes through the one function that holds the lock.
    func testTheRecordIsDeletedOnlyInsideTheLockedRemoval() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("PathChanger/Device/PersistentLocationBridge.swift"),
            encoding: .utf8
        )
        let deletion = "removeItem(at: paths.recordURL)"
        XCTAssertEqual(source.components(separatedBy: deletion).count - 1, 1, "helper.json is deleted in more than one place")
        guard let deletionRange = source.range(of: deletion),
              let functionRange = source.range(of: "func ", options: .backwards, range: source.startIndex..<deletionRange.lowerBound) else {
            return XCTFail("no helper.json deletion found")
        }
        let signature = source[functionRange.lowerBound...].prefix(while: { $0 != "(" })
        XCTAssertEqual(signature, "func removeArtifactsUnderRecordLock", "helper.json is deleted outside the locked removal")
        XCTAssertTrue(source.contains("try HelperRecordLock.withLock(recordURL: paths.recordURL)"), "the removal does not take the record lock")
    }
}

/// P2-4 (R-16, F-26): the stdio-pipe bridge machinery, its unused event surface and the
/// legacy subprocess Clear/availability paths had no production caller. They stay gone:
/// the managed helper socket (`sendCommandSerialized`) and `AppState.clearLocation` are
/// the live paths, and both must still be present.
final class DeadBridgeMachineryTests: XCTestCase {
    /// The non-comment lines of one production file, trimmed.
    private func productionLines(_ relativePath: String) throws -> [String] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
    }

    private func hits(_ patterns: [String], in lines: [String]) -> [String] {
        lines.filter { line in patterns.contains { line.range(of: $0, options: .regularExpression) != nil } }
    }

    func testThePersistentBridgeHasNoStdioProcessMachinery() throws {
        let bridge = try productionLines("PathChanger/Device/PersistentLocationBridge.swift")
        let retired = [
            #"private var process: Process"#, #"\bstdinPipe\b"#, #"\bstdoutPipe\b"#, #"\bstderrPipe\b"#,
            #"\bresponseBuffer\b"#, #"\bpendingContinuation\b"#, #"\btimeoutTask\b"#,
            #"\breadyContinuation\b"#, #"\breadyTimeoutTask\b"#, #"\bisIntentionalStop\b"#,
            #"func waitForReady\("#, #"func handleOutput\("#, #"func handleTermination\("#, #"func cleanup\(\)"#,
            #"PersistentBridgeReadinessGate"#, #"PersistentBridgeTerminationEvents"#, #"mutating func cancel\(\)"#
        ]
        XCTAssertEqual(hits(retired, in: bridge), [], "the dead stdio bridge machinery is back")
        XCTAssertFalse(hits([#"requestGate\.begin\("#], in: bridge).isEmpty, "the live socket request gate is missing")
    }

    func testThePersistentBridgeHasNoUnusedEventSurface() throws {
        let bridge = try productionLines("PathChanger/Device/PersistentLocationBridge.swift")
        let retired = [#"func events\(\)"#, #"func emit\("#, #"\beventHub\b"#, #"PersistentBridgeEventHub"#]
        XCTAssertEqual(hits(retired, in: bridge), [], "the bridge exposes an event stream nothing publishes to")
    }

    func testTheLegacySubprocessClearAndAvailabilityPathsAreGone() throws {
        let bridge = try productionLines("PathChanger/Device/DevLocationBridge.swift")
        let retired = [
            #"func clearLocation\(for device: Device\)"#, #"func checkAvailability\("#,
            #"func buildLocationArguments\("#, #"func buildDvtArguments\("#
        ]
        XCTAssertEqual(hits(retired, in: bridge), [], "a legacy subprocess Clear or availability path is back")
        XCTAssertFalse(hits([#"PersistentLocationBridge\.shared\.clearLocation\("#], in: bridge).isEmpty,
                       "the acknowledged Clear through the managed helper is missing")

        let simulation = try productionLines("PathChanger/Core/StateManagers/SimulationStateManager.swift")
        XCTAssertEqual(hits([#"func clearLocation\("#], in: simulation), [],
                       "SimulationStateManager has its own unacknowledged Clear again")
        let app = try productionLines("PathChanger/PathChangerApp.swift")
        XCTAssertFalse(hits([#"func clearLocation\(reconcilingConnection"#], in: app).isEmpty,
                       "the live AppState Clear is missing")
    }
}

/// PR 24 review round 2: holds a runtime rebuild open on the session gate until `end()`.
@MainActor
final class RuntimeRebuildHold {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false // PR 24 review round 3: an end before the rebuild arrives lets it through
    private var task: Task<DependencyValidator.RuntimeRebuildOutcome?, Never>?

    static func begin(_ testCase: XCTestCase) async -> RuntimeRebuildHold {
        let hold = RuntimeRebuildHold()
        let validator = DependencyValidator(check: { [] }, rebuild: { await hold.wait(); return "ok" })
        let previous = ManagedRuntimeChangeGate.validator
        ManagedRuntimeChangeGate.validator = { validator }
        testCase.addTeardownBlock { @MainActor in
            await hold.end()
            ManagedRuntimeChangeGate.validator = previous
        }
        hold.task = Task { await validator.rebuildRuntimeFromTestedLock() }
        for _ in 0..<200 where !hold.entered { await Task.yield() }
        XCTAssertTrue(hold.entered, "the rebuild never reached the session hold")
        return hold
    }

    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func end() async {
        released = true
        continuation?.resume()
        continuation = nil
        _ = await task?.value
    }
}

/// PR 24 review round 2 (cubic, sourcery, coderabbit): a rebuild never lands under a check already
/// running, a restart never stops a tunnel it cannot start again, and an automatic reconnect waits
/// for the rebuild instead of spending its attempts on refusals.
@MainActor
final class RuntimeRebuildGuardRound2Tests: XCTestCase {
    private func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !(await condition()) {
            guard Date() < deadline else { XCTFail("timed out"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testARebuildWaitsForACheckAlreadyRunning() async {
        var pausedCheck: CheckedContinuation<Void, Never>?
        var checks = 0
        var rebuildStarted = false
        let stale = DependencyValidator.ValidationError(type: .pythonMissing, message: "stale", suggestion: "")
        let validator = DependencyValidator(check: {
            checks += 1
            guard checks == 1 else { return [] }
            await withCheckedContinuation { pausedCheck = $0 }
            return [stale]
        }, rebuild: { rebuildStarted = true; return "ok" })
        let check = Task { await validator.validateAll() }
        for _ in 0..<200 where pausedCheck == nil { await Task.yield() }
        let rebuild = Task { await validator.rebuildRuntimeFromTestedLock() }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(validator.isChangingRuntime)
        XCTAssertFalse(rebuildStarted, "the rebuild changed the runtime under a running check")
        guard let paused = pausedCheck else { return XCTFail("the check never reached its pause") }
        paused.resume()
        await check.value
        let outcome = await rebuild.value
        XCTAssertEqual(outcome?.succeeded, true)
        XCTAssertEqual(validator.validationStatus, .valid, "the earlier check's result landed on the rebuild's")
        XCTAssertFalse(validator.showsRepairView)
        XCTAssertEqual(checks, 2)
    }

    func testARestartDuringARebuildLeavesTheTunnelAlone() async {
        let manager = TunneldManager.shared
        manager.resetStopLatchForTesting()
        addTeardownBlock { @MainActor in manager.resetStopLatchForTesting() }
        _ = await RuntimeRebuildHold.begin(self)
        await manager.restartTunnel()
        XCTAssertFalse(manager.isStoppedByUser, "the restart stopped the tunnel before its start was refused")
        XCTAssertEqual(manager.lastError, ManagedRuntimeChangeGate.refusalMessage)
    }

    func testATunnelReconnectWaitsForARebuildWithoutSpendingAttempts() async throws {
        let udid = "00008130-0011223344556677"
        let tunnel = FakeReconnectTunnel()
        tunnel.automaticStartResult = .running
        let sleeper = ControlledReconnectSleeper()
        let clock = ReconnectTestClock()
        let reconnector = TunnelAutoReconnector(environment: TunnelAutoReconnectEnvironment(
            isEnabled: true, tunnel: tunnel, sleeper: sleeper, now: { clock.now }
        ))
        addTeardownBlock { @MainActor in reconnector.cancel() }
        let rebuild = await RuntimeRebuildHold.begin(self)
        tunnel.state = .running
        reconnector.noteVisibleDevices([])
        tunnel.state = .error("Health check failed")
        try await waitFor { await sleeper.pendingCount() == 1 }
        clock.now += 3
        reconnector.noteVisibleDevices([udid])
        try await waitFor {
            let requests = await sleeper.recordedRequests().count
            let pending = await sleeper.pendingCount()
            return requests == 2 && pending == 1
        }
        let deferral = await sleeper.recordedRequests().last
        XCTAssertEqual(deferral, TunnelAutoReconnector.runtimeChangeRecheckSeconds)
        XCTAssertTrue(tunnel.automaticStarts.isEmpty, "an attempt ran during the rebuild")
        await rebuild.end()
        await sleeper.releaseOldest()
        try await waitFor { tunnel.automaticStarts == [udid] }
        try await waitFor { !reconnector.isReconnecting }
        XCTAssertNil(reconnector.exhaustedLimit)
    }
}

/// PR 24 review round 3 (cubic P1, coderabbit): a foreign helper's replacement stops the orphan and
/// then launches, so a rebuild that begins between the two waits for the launch instead of leaving
/// no helper (and the orphan's held sessions ended); recovery's wait for a rebuild ends with its
/// budget; and the rebuild hold these tests use cannot pass vacuously or hang.
@MainActor
final class RuntimeRebuildGuardRound3Tests: XCTestCase {
    private func install(_ validator: DependencyValidator) {
        let previous = ManagedRuntimeChangeGate.validator
        ManagedRuntimeChangeGate.validator = { validator }
        addTeardownBlock { @MainActor in ManagedRuntimeChangeGate.validator = previous }
    }

    private func waitFor(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !(await condition()) {
            guard Date() < deadline else { XCTFail("timed out"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testARebuildBegunDuringAReplacementWaitsForItsLaunch() async throws {
        var staged = false
        let validator = DependencyValidator(check: { [] }, rebuild: { staged = true; return "ok" })
        install(validator)
        var stopped: CheckedContinuation<Void, Never>?
        var launchRefusal: Error?
        let replacement = Task { @MainActor in
            try await ManagedRuntimeChangeGate.holdingRuntime("Location helper replacement") {
                await withCheckedContinuation { stopped = $0 } // the orphan is stopped; the launch comes next
                do { try ManagedRuntimeChangeGate.refuseIfChanging("Location helper launch") } catch { launchRefusal = error }
            }
        }
        for _ in 0..<200 where stopped == nil { await Task.yield() }
        guard let stopped else { return XCTFail("the replacement never reached its stop") }
        let rebuild = Task { await validator.rebuildRuntimeFromTestedLock() }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(validator.isChangingRuntime, "the rebuild began")
        XCTAssertFalse(staged, "the rebuild staged a runtime between the replacement's stop and its launch")
        stopped.resume()
        try await replacement.value
        XCTAssertNil(launchRefusal, "the launch was refused after the orphan was stopped: no helper is left")
        let outcome = await rebuild.value
        XCTAssertEqual(outcome?.succeeded, true)
        XCTAssertTrue(staged, "the rebuild ran once the replacement ended")
    }

    func testAReplacementRefusedDuringARebuildStopsNothing() async {
        _ = await RuntimeRebuildHold.begin(self)
        var ran = false
        do {
            try await ManagedRuntimeChangeGate.holdingRuntime("Location helper replacement") { ran = true }
            XCTFail("the replacement was not refused during a rebuild")
        } catch {
            XCTAssertEqual(error as? ManagedRuntimeChangeError, ManagedRuntimeChangeError(message: ManagedRuntimeChangeGate.refusalMessage))
        }
        XCTAssertFalse(ran, "the orphan would have been stopped during the rebuild")
    }

    func testARebuildWaitEndsWithTheRecoveryBudget() async throws {
        _ = await RuntimeRebuildHold.begin(self)
        let sleeper = ControlledReconnectSleeper()
        var remaining: TimeInterval = 7
        var result: Bool?
        let wait = Task { @MainActor in
            result = await ManagedRuntimeChangeGate.waitUntilUnchanged(
                sleeper: sleeper, budgetEnded: { remaining <= 0 }, cappedToBudget: { min($0, remaining) }
            )
        }
        addTeardownBlock { @MainActor in wait.cancel() }
        try await waitFor { await sleeper.pendingCount() == 1 }
        remaining = 2
        await sleeper.releaseOldest()
        try await waitFor { await sleeper.recordedRequests().count == 2 }
        remaining = 0
        await sleeper.releaseOldest()
        try await waitFor { result != nil }
        XCTAssertEqual(result, false, "the wait went on past the recovery budget while the rebuild continued")
        let requests = await sleeper.recordedRequests()
        XCTAssertEqual(requests, [5, 2], "each recheck is capped to what is left of the budget")
    }

    func testTheReplacementAndTheRecoveryWaitUseTheGateAsDesigned() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: root.appendingPathComponent("PathChanger/Device/PersistentLocationBridge.swift"), encoding: .utf8)
        XCTAssertTrue(
            bridge.contains(#"ManagedRuntimeChangeGate.holdingRuntime("Location helper replacement") { try await helperController.replaceForeignHelper() }"#),
            "the orphan's stop and the launch are not one use of the runtime"
        )
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("budgetEnded: automaticReconnectBudgetExhausted,"), "recovery's rebuild wait ignores the 30-minute budget")
        XCTAssertTrue(app.contains("cappedToBudget: cappedToAutomaticReconnectBudget"), "a rebuild recheck can outlast the budget")
    }

    func testARuntimeRebuildHoldEndedBeforeItsRebuildArrivesLetsItThrough() async {
        let hold = RuntimeRebuildHold()
        await hold.end()
        var arrived = false
        let arrival = Task { @MainActor in await hold.wait(); arrived = true }
        for _ in 0..<200 where !arrived { await Task.yield() }
        XCTAssertTrue(arrived, "a hold released before its rebuild arrives parks the rebuild forever")
        if !arrived { await hold.end() } // without the fix: let the parked arrival go
        await arrival.value
    }
}

/// BLOCKER 2026-12-10: Start failed with "Location helper adoption evidence does not match: bridge_path" whenever the
/// app ran from a path under a symlink (/tmp -> /private/tmp; Gatekeeper App Translocation under /private/var/folders).
/// The helper records `os.path.realpath` of its interpreter and of itself, so the app must resolve its launch inputs
/// the same way, and still refuse a helper that names another bridge.
@MainActor
final class LocationHelperAdoptionPathTests: XCTestCase {
    private var root: URL!
    private var sleeper: Process?

    override func setUpWithError() throws {
        // The app is handed the symlinked path; the helper records the real one under /private.
        root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("pathchanger-realpath-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resolved = try XCTUnwrap(Self.realPath(root.path))
        XCTAssertTrue(resolved.hasPrefix("/private/"), "harness: /tmp does not lead into /private here: \(resolved)")
    }

    override func tearDownWithError() throws {
        if let sleeper {
            if sleeper.isRunning { sleeper.terminate() }
            TestProcessWatchdog.waitUntilExit(sleeper)
        }
        try TestDirectoryCleanup.remove(root, createdAt: root)
    }

    func testAHelperRecordingTheRealPathsOfASymlinkedLaunchIsAdopted() async throws {
        let controller = try makeController()
        try writeRecord(pythonPath: try XCTUnwrap(Self.realPath(python.path)),
                        bridgePath: try XCTUnwrap(Self.realPath(bridge.path)))
        let error = await refreshError(controller)
        XCTAssertNil(error as? ManagedLocationHelperRecord.AdoptionError,
                     "the helper this app launched from a symlinked path was refused: \(String(describing: error))")
        // Past the evidence check the refresh dials the recorded socket, which nothing serves here.
        XCTAssertTrue(error is ManagedLocationHelperClient.ClientError,
                      "harness: expected the socket dial to fail after adoption, got \(String(describing: error))")
    }

    func testAHelperRecordingAnotherBridgeOrPythonIsStillRefused() async throws {
        let controller = try makeController()
        // Same contents, another file: only the path differs, so only the path can refuse it.
        let otherBridge = root.appendingPathComponent("other_location_bridge.py")
        let otherPython = root.appendingPathComponent("other_python3")
        try FileManager.default.copyItem(at: bridge, to: otherBridge)
        try FileManager.default.copyItem(at: python, to: otherPython)
        let realPython = try XCTUnwrap(Self.realPath(python.path))
        let realBridge = try XCTUnwrap(Self.realPath(bridge.path))
        let recordedPaths: [String: (python: String, bridge: String)] = [
            "bridge_path": (realPython, try XCTUnwrap(Self.realPath(otherBridge.path))),
            "python_path": (try XCTUnwrap(Self.realPath(otherPython.path)), realBridge)
        ]
        for (field, paths) in recordedPaths {
            try writeRecord(pythonPath: paths.python, bridgePath: paths.bridge)
            let error = await refreshError(controller)
            XCTAssertEqual(error as? ManagedLocationHelperRecord.AdoptionError, .evidenceMismatch(field),
                           "a helper naming another \(field) was not refused: \(String(describing: error))")
        }
    }

    func testLaunchInputsResolveLikePythonsRealpath() throws {
        let file = root.appendingPathComponent("location_bridge.py")
        try Data("bridge stand-in".utf8).write(to: file)
        let link = root.appendingPathComponent("linked_bridge.py")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let real = try XCTUnwrap(Self.realPath(file.path))
        XCTAssertEqual(ManagedLocationHelperController.canonicalLaunchInputPath(file.path), real)
        XCTAssertEqual(ManagedLocationHelperController.canonicalLaunchInputPath(link.path), real)
        // A missing file keeps the earlier form; hashing it then fails as before.
        let missing = root.appendingPathComponent("missing.py").path
        XCTAssertEqual(ManagedLocationHelperController.canonicalLaunchInputPath(missing),
                       URL(fileURLWithPath: missing).resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private var paths: ManagedLocationHelperPaths {
        ManagedLocationHelperPaths(baseDirectory: root.appendingPathComponent("helper", isDirectory: true))
    }

    private var python: URL { root.appendingPathComponent("python3") }
    private var bridge: URL { root.appendingPathComponent("location_bridge.py") }

    private func makeController() throws -> ManagedLocationHelperController {
        try Data("python stand-in".utf8).write(to: python)
        try Data("bridge stand-in".utf8).write(to: bridge)
        return ManagedLocationHelperController(paths: paths, pythonPath: python.path, bridgePath: bridge.path)
    }

    /// The record `scripts/location_bridge.py` writes, naming a live stand-in process.
    private func writeRecord(pythonPath: String, bridgePath: String) throws {
        let token = try paths.prepare()
        if sleeper == nil {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try TestProcessWatchdog.run(process, seconds: 60, label: "adoption-path stand-in helper")
            sleeper = process
        }
        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let record: [String: Any] = [
            "protocol_version": 1,
            "helper_id": UUID().uuidString,
            "pid": Int(try XCTUnwrap(sleeper).processIdentifier),
            "socket_path": paths.socketURL.path,
            "python_path": pythonPath,
            "python_sha256": hex(try Data(contentsOf: URL(fileURLWithPath: pythonPath))),
            "bridge_path": bridgePath,
            "bridge_sha256": hex(try Data(contentsOf: URL(fileURLWithPath: bridgePath))),
            "token_sha256": hex(Data(token.utf8)),
            "active_sessions": [],
            "recent_results": []
        ]
        try JSONSerialization.data(withJSONObject: record).write(to: paths.recordURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                              ofItemAtPath: paths.recordURL.path)
    }

    private func refreshError(_ controller: ManagedLocationHelperController) async -> Error? {
        do {
            _ = try await controller.refreshConnection()
            return nil
        } catch {
            return error
        }
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
