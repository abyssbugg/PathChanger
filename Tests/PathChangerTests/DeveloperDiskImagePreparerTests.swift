import XCTest
@testable import PathChanger

/// The Developer Disk Image gate asks only the location helper (Part C S2b, OA12). A
/// helper that cannot answer is classified by its typed result, never by its text:
/// cannot reach the phone -> connection loss; Stop latch -> cancellation; anything else
/// (Local Network block, "not connected", other failures) -> preparation failure.
final class DeveloperDiskImagePreparerTests: XCTestCase {
    private let udid = "00008130-001234567890ABCD"
    private let r5Text = "PathChanger couldn't check whether the iPhone is ready for location. Press Move again, or reconnect."

    // MARK: The helper answers

    func testHelperSaysMountedSoNothingIsMountedAndTheAnswerIsCached() async throws {
        let helper = FakeDiskImageHelper(status: .mounted)
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)

        try await preparer.ensureMounted(udid: udid)
        try await preparer.ensureMounted(udid: udid)

        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)"], "a mounted image is cached")
        let known = await preparer.isKnownMounted(udid: udid)
        XCTAssertTrue(known)
    }

    func testHelperSaysNotMountedSoTheHelperMounts() async throws {
        let helper = FakeDiskImageHelper(status: .notMounted, mount: .mounted)
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)

        try await preparer.ensureMounted(udid: udid)

        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "mount \(udid)"])
        let known = await preparer.isKnownMounted(udid: udid)
        XCTAssertTrue(known)
    }

    func testIsDeveloperDiskImageMountedReadsTheHelper() async throws {
        let notMounted = DeveloperDiskImagePreparer(helper: FakeDiskImageHelper(status: .notMounted).channel)
        let notMountedAnswer = try await notMounted.isDeveloperDiskImageMounted(udid: udid)
        XCTAssertFalse(notMountedAnswer)
        let mounted = DeveloperDiskImagePreparer(helper: FakeDiskImageHelper(status: .mounted).channel)
        let mountedAnswer = try await mounted.isDeveloperDiskImageMounted(udid: udid)
        XCTAssertTrue(mountedAnswer)
    }

    func testHelperMountFailureIsAPreparationFailure() async {
        let helper = FakeDiskImageHelper(status: .notMounted, mount: .failed("MountError: personalization failed"))
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        do {
            try await preparer.ensureMounted(udid: udid)
            XCTFail("expected a mount failure")
        } catch DeveloperDiskImagePreparer.PreparationError.mountFailed(let output) {
            XCTAssertTrue(output.contains("personalization failed"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testForgetAsksTheHelperAgain() async throws {
        let helper = FakeDiskImageHelper(status: .mounted)
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        try await preparer.ensureMounted(udid: udid)
        await preparer.forget(udid: udid)
        try await preparer.ensureMounted(udid: udid)
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "status \(udid)"])
    }

    // MARK: The helper holds no connection: it is opened once

    func testMoveAfterALossOpensTheHelperConnectionAndAsksTheHelperAgain() async throws {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            thenStatus: [.mounted],
            connect: .connected
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        try await preparer.ensureMounted(udid: udid)
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "connect \(udid)", "status \(udid)"])
    }

    func testAHelperThatIsNotRunningIsStartedThroughTheConnectPathToo() async throws {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.helperNotRunningDetail),
            thenStatus: [.notMounted],
            mount: .mounted,
            connect: .connected
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        try await preparer.ensureMounted(udid: udid)
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "connect \(udid)", "status \(udid)", "mount \(udid)"])
    }

    // MARK: Classification (owner decisions Q-S2b-1 and Q-S2b-2)

    func testAHelperThatCannotReachThePhoneIsAConnectionLossWithItsDetail() async {
        let detail = "DVT lanes unavailable (userspace tunnel: DeviceNotFoundError: usbmux has no device matching udid)"
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            connect: .deviceNotVisible(detail)
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        do {
            try await preparer.ensureMounted(udid: udid)
            XCTFail("expected a connection loss")
        } catch PersistentLocationBridge.PersistentBridgeError.deviceNotVisible(let reported) {
            XCTAssertEqual(reported, detail, "the helper's detail is kept for diagnostics")
        } catch {
            XCTFail("unexpected \(error)")
        }
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "connect \(udid)"], "no second status and no mount")
    }

    func testALocalNetworkBlockIsAPreparationFailureNotAConnectionLoss() async {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            connect: .localNetworkBlocked("OSError: [Errno 65] No route to host")
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: "Errno 65")
    }

    func testAnyOtherConnectFailureIsAPreparationFailure() async {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            connect: .failed("Bridge error: PairingError: the iPhone has not trusted this Mac")
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: "PairingError")
    }

    func testTheStopLatchIsACancellationNothingIsCheckedOrMounted() async {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            connect: .stoppedByUser
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        do {
            try await preparer.ensureMounted(udid: udid)
            XCTFail("expected a cancellation")
        } catch is CancellationError {
            // Move and the recovery burst both treat this as "nothing was sent".
        } catch {
            XCTFail("unexpected \(error)")
        }
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "connect \(udid)"])
    }

    func testStillNotConnectedAfterOpeningIsAPreparationFailure() async {
        let helper = FakeDiskImageHelper(
            status: .unavailable(HelperDiskImageStatus.notConnectedDetail),
            thenStatus: [.unavailable(HelperDiskImageStatus.notConnectedDetail)],
            connect: .connected
        )
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: HelperDiskImageStatus.notConnectedDetail)
    }

    func testAHelperThatAskedAndFailedIsAPreparationFailureAndIsNotReconnected() async {
        // Only "not connected" / "not running" open a connection: any other failure is the
        // helper's answer about a connection it holds.
        let helper = FakeDiskImageHelper(status: .unavailable("TimeoutError: DDI status timed out after 10s"),
                                         connect: .connected)
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: "timed out")
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)"])
    }

    func testAChannelThatCannotOpenAConnectionIsAPreparationFailure() async {
        let helper = FakeDiskImageHelper(status: .unavailable(HelperDiskImageStatus.notConnectedDetail))
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: HelperDiskImageStatus.notConnectedDetail)
    }

    func testAMountTheHelperCannotRunBecauseItLostTheConnectionIsAPreparationFailure() async {
        let helper = FakeDiskImageHelper(status: .notMounted,
                                         mount: .unavailable(HelperDiskImageStatus.notConnectedDetail))
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: HelperDiskImageStatus.notConnectedDetail)
    }

    /// Known limitation (S2b, D18): over usbmux direct on iOS 27+ the helper's mount
    /// raises RSDRequiredError; the CLI used to retry over a tunnel, and nothing does now.
    func testARSDRequiredMountIsAPreparationFailureWithNoFallback() async {
        let helper = FakeDiskImageHelper(status: .notMounted,
                                         mount: .unavailable("RSDRequiredError: this command needs a tunnel"))
        let preparer = DeveloperDiskImagePreparer(helper: helper.channel)
        await assertHelperUnavailable(preparer, detailContains: "RSDRequiredError")
        let calls = await helper.calls
        XCTAssertEqual(calls, ["status \(udid)", "mount \(udid)"], "the helper is the only path")
    }

    func testThePreparationFailureUsesTheFrozenR5TextAndKeepsTheDetail() {
        let error = DeveloperDiskImagePreparer.PreparationError.helperUnavailable("detail from the helper")
        XCTAssertEqual(error.localizedDescription, r5Text)
        XCTAssertEqual(DeveloperDiskImagePreparer.PreparationError.helperUnavailableText, r5Text)
        XCTAssertEqual(error.failureReason, "detail from the helper")
    }

    // MARK: How the Move path classifies what the preparer throws

    @MainActor
    func testTheBridgeKeepsTheHelpersTypedConnectClassification() {
        typealias BridgeError = PersistentLocationBridge.PersistentBridgeError
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: BridgeError.deviceNotVisible("a")),
                       .deviceNotVisible("a"))
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: BridgeError.localNetworkBlocked("b")),
                       .localNetworkBlocked("b"))
        let other = BridgeError.bridgeError("PairingError: not trusted")
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: other),
                       .failed(other.localizedDescription))
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: BridgeError.timeout),
                       .failed(BridgeError.timeout.localizedDescription))

        // From the helper's wire reply: its typed reason and code, never its text. The
        // Local Network code wins over "not visible" (both can be set).
        let notVisible = PersistentLocationBridge.connectFailure(
            error: "DVT lanes unavailable", reason: "device_not_visible", code: nil)
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: notVisible),
                       .deviceNotVisible("DVT lanes unavailable"))
        let blocked = PersistentLocationBridge.connectFailure(
            error: "DVT lanes unavailable", reason: "device_not_visible",
            code: PersistentLocationBridge.localNetworkBlockedCode)
        XCTAssertEqual(PersistentLocationBridge.diskImageConnectResult(for: blocked),
                       .localNetworkBlocked("DVT lanes unavailable"))
        let untyped = PersistentLocationBridge.connectFailure(
            error: "DeviceNotFoundError: usbmux has no device matching udid", reason: nil, code: nil)
        guard case .failed = PersistentLocationBridge.diskImageConnectResult(for: untyped) else {
            return XCTFail("text that only looks like absence is not classified as a loss")
        }
    }

    @MainActor
    func testTheRejectionPathCountsOnlyTheUnreachableHelperAsAConnectionLoss() throws {
        func rejected(with error: Error) throws -> LocationSessionState {
            let coordinator = LocationSessionCoordinator(injector: FakeLocationInjector())
            let target = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
            coordinator.select(target, mode: .teleport)
            coordinator.connectionReady(LocationSessionIdentity(
                stableDeviceID: udid, transport: .wifi, endpointClass: .direct, generation: 1))
            let request = try coordinator.beginApplication()
            XCTAssertNil(coordinator.reject(requestID: request.id, error: error))
            return coordinator.state
        }

        let lost = try rejected(with: PersistentLocationBridge.PersistentBridgeError.deviceNotVisible("x"))
        guard case .failed = lost.connection else {
            return XCTFail("an unreachable helper is a connection loss, got \(lost.connection)")
        }

        let notLost = try rejected(with: DeveloperDiskImagePreparer.PreparationError.helperUnavailable(
            "macOS blocks the location helper's local network access: OSError: [Errno 65]"))
        guard case .ready = notLost.connection else {
            return XCTFail("a preparation failure leaves the connection alone, got \(notLost.connection)")
        }
        XCTAssertEqual(notLost.application, .failed(r5Text))
    }

    // MARK: No CLI mounter in any connection path (OA12)

    /// Source-level guard: no app source passes `mounter` as a pymobiledevice3 command. The
    /// helper's DDI commands are the only Developer Disk Image path; a new subprocess route
    /// would have to remove this test, on purpose.
    func testNoAppSourceStartsAMounterSubprocess() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PathChanger", isDirectory: true)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "the scan must see the app sources")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("\"mounter\""),
                           "\(file.lastPathComponent) builds a `mounter` subprocess command")
        }
    }

    // MARK: Helpers

    private func assertHelperUnavailable(
        _ preparer: DeveloperDiskImagePreparer,
        detailContains fragment: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await preparer.ensureMounted(udid: udid)
            XCTFail("expected a preparation failure", file: file, line: line)
        } catch let error as DeveloperDiskImagePreparer.PreparationError {
            guard case .helperUnavailable(let detail) = error else {
                return XCTFail("expected helperUnavailable, got \(error)", file: file, line: line)
            }
            XCTAssertTrue(detail.contains(fragment), "\(detail) should contain \(fragment)", file: file, line: line)
            XCTAssertEqual(error.localizedDescription, r5Text, file: file, line: line)
        } catch {
            XCTFail("expected a preparation failure, got \(error)", file: file, line: line)
        }
    }
}

private actor FakeDiskImageHelper {
    private(set) var calls: [String] = []
    /// Answered in order; the last one repeats.
    private var statusReplies: [HelperDiskImageStatus]
    private let mountReply: HelperDiskImageMountResult
    /// What opening the helper's device connection returns; nil: the channel cannot open one.
    private let connectReply: HelperDiskImageConnectResult?

    init(
        status: HelperDiskImageStatus,
        thenStatus: [HelperDiskImageStatus] = [],
        mount: HelperDiskImageMountResult = .failed("unexpected mount"),
        connect: HelperDiskImageConnectResult? = nil
    ) {
        statusReplies = [status] + thenStatus
        mountReply = mount
        connectReply = connect
    }

    func status(_ udid: String) -> HelperDiskImageStatus {
        calls.append("status \(udid)")
        return statusReplies.count > 1 ? statusReplies.removeFirst() : statusReplies[0]
    }

    func mount(_ udid: String) -> HelperDiskImageMountResult {
        calls.append("mount \(udid)")
        return mountReply
    }

    func connect(_ udid: String) -> HelperDiskImageConnectResult {
        calls.append("connect \(udid)")
        return connectReply ?? .failed("no connect reply")
    }

    nonisolated var channel: HelperDiskImageChannel {
        let connect: (@Sendable (String) async -> HelperDiskImageConnectResult)?
        if connectReply == nil {
            connect = nil
        } else {
            connect = { udid in await self.connect(udid) }
        }
        return HelperDiskImageChannel(
            status: { await self.status($0) },
            mount: { await self.mount($0) },
            connect: connect
        )
    }
}
