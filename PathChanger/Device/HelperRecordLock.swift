import Foundation

/// P2-1 follow-up (R-12): the exclusive `flock` on `helper.json.lock` that every writer of
/// the location helper's record takes (`scripts/location_bridge.py` `_helper_record_lock`).
///
/// A second PathChanger can launch its own helper on the same paths, so one actor's
/// ordering cannot keep a successor's publish out of the app's check-then-delete of a dead
/// helper's record. Hold it only for a record read and a few unlinks, never across an
/// await. The lock file is owner-only, never followed through a symlink and never
/// unlinked (unlinking would let two writers lock two different files). Without the
/// directory there is no record to protect, and the body runs unlocked.
enum HelperRecordLock {
    static func withLock<T>(recordURL: URL, _ body: () throws -> T) throws -> T {
        let descriptor = open(recordURL.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == ENOENT { return try body() }
            throw ManagedLocationHelperController.ControllerError.unsafeRecord
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else {
            throw ManagedLocationHelperController.ControllerError.unsafeRecord
        }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw ManagedLocationHelperController.ControllerError.unsafeRecord }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}

/// PR 12 review (BL-003): the helper record's entry for one command, if it finished.
extension ManagedLocationHelperRecord {
    func recordedResult(deviceID: String, requestID: UUID, generation: UInt64) -> ManagedLocationHelperResult? {
        recentResults?.last { $0.matches(deviceID: deviceID, requestID: requestID, generation: generation) }
    }
}

extension ManagedLocationHelperClient.ClientError {
    /// A read or write that fails because the caller cancelled (the cancel shuts the
    /// socket down) is the cancellation, not a helper failure that discards the helper.
    static func failure(_ base: Self, cancelled: Bool) -> Error {
        cancelled ? CancellationError() : base
    }
}

/// PR 12 review (BL-005): a set_location the helper finished after its caller cancelled
/// (Stop) is on the phone. Read the helper's record a few times for its result, so the
/// app reports what the phone holds. The reads run in their own task, so the caller's
/// cancellation cannot cut them short. One deadline bounds the whole reconciliation, a
/// read stalled on the helper's ping included (PR 12 review round 2): it holds the
/// serialized command slot, so Clear waits behind it.
enum CancelledCommandReconciliation {
    static let attempts = 10
    static let spacingNanoseconds: UInt64 = 100_000_000
    static let deadlineNanoseconds: UInt64 = 1_500_000_000

    static func recordedResponse(
        deviceID: String,
        requestID: UUID,
        generation: UInt64,
        readRecord: @escaping @Sendable () async -> ManagedLocationHelperRecord?,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> PersistentBridgeWireResponse? {
        await Task {
            await withTaskGroup(of: PersistentBridgeWireResponse?.self) { group in
                group.addTask {
                    for attempt in 0..<attempts {
                        if Task.isCancelled { return nil }
                        if attempt > 0 { await sleep(spacingNanoseconds) }
                        if let result = await readRecord()?.recordedResult(
                            deviceID: deviceID, requestID: requestID, generation: generation
                        ) {
                            return try? result.wireResponse()
                        }
                    }
                    return nil
                }
                // The deadline is real time, never the injected spacing sleep.
                group.addTask {
                    try? await Task.sleep(nanoseconds: deadlineNanoseconds)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }.value
    }
}

/// AUDIT-03: a command that timed out may still have reached the phone. Read the helper's
/// record a few times for its result. A Stop during the reads is the caller's cancellation,
/// not a failed reconciliation: the healthy helper is kept (PR 12 review round 2).
@MainActor
enum TimedOutCommandReconciliation {
    enum Outcome {
        case recorded(PersistentBridgeWireResponse)
        case cancelled
        case failed(Error)
    }

    static let attempts = 3
    static let spacingNanoseconds: UInt64 = 500_000_000

    /// `read` refreshes the helper connection and returns the command's recorded result, or nil.
    static func reconcile(
        read: () async throws -> PersistentBridgeWireResponse?,
        sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> Outcome {
        var lastError: Error?
        for attempt in 0..<attempts {
            if Task.isCancelled { return .cancelled }
            if attempt > 0 { await sleep(spacingNanoseconds) }
            do {
                if let response = try await read() { return .recorded(response) }
            } catch {
                if error is CancellationError || Task.isCancelled { return .cancelled }
                lastError = error
            }
        }
        // A Stop while the last read returned normally, without the result, is the
        // cancellation too: the read does not have to throw (PR 12 review round 3).
        if Task.isCancelled { return .cancelled }
        return .failed(lastError ?? PersistentLocationBridge.PersistentBridgeError.timeout)
    }
}

extension PersistentLocationBridge {
    /// P0-4: runs the post-acknowledgement refresh and durable confirmation. Once the
    /// provider acknowledged, a failure here must not read as a command that never ran.
    static func confirmingAfterAcknowledgement(
        _ acknowledgement: LocationProviderAcknowledgement,
        _ confirm: @escaping () async throws -> Void
    ) async throws -> LocationProviderAcknowledgement {
        do {
            // Its own task: a caller cancelled after the provider applied (Stop, then the
            // helper's record shows the result) must not cancel the refresh's ping and
            // discard the healthy helper (PR 12 review round 2).
            try await Task { try await confirm() }.value
        } catch {
            // Every failure here, a cancellation too, comes after the provider applied
            // the command: the acknowledgement travels with it (audit #12, R-14).
            throw PersistentBridgeError.acknowledgedButUnconfirmed(acknowledgement, error.localizedDescription)
        }
        return acknowledgement
    }

    /// Resolve the helper script path: bundle first, optional DEBUG workspace CWD fallback,
    /// then executable-relative Resources. Release builds never fall back to CWD (BL-022 / AUDIT-19).
    nonisolated static func resolveBridgeScriptPath(
        bundlePath: String?,
        workspacePath: String,
        executablePath: String?,
        allowWorkspaceFallback: Bool,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        if let bundlePath, fileExists(bundlePath) { return bundlePath }
        if allowWorkspaceFallback, fileExists(workspacePath) { return workspacePath }
        if let executablePath {
            let execDir = (executablePath as NSString).deletingLastPathComponent
            let relativePath = (execDir as NSString).appendingPathComponent("../Resources/scripts/location_bridge.py")
            if fileExists(relativePath) { return relativePath }
        }
        return nil
    }
}

/// Coordinates concurrent `PersistentLocationBridge.start()` callers on `@MainActor`:
/// callers share one in-flight launch, a cancelled waiter throws `CancellationError`
/// immediately without disrupting other live waiters, and the shared launch task cancels
/// once its last waiter cancels (BL-022 / AUDIT-19).
@MainActor
final class InFlightBridgeStart {
    let id = UUID()
    let replacingOtherBuild: Bool
    private var task: Task<Void, Error>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var completedResult: Result<Void, Error>?

    init(replacingOtherBuild: Bool) {
        self.replacingOtherBuild = replacingOtherBuild
    }

    func attach(_ task: Task<Void, Error>) {
        self.task = task
    }

    func finish(_ result: Result<Void, Error>) {
        guard completedResult == nil else { return }
        completedResult = result
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values {
            continuation.resume(with: result)
        }
    }

    func wait() async throws {
        if let completedResult {
            try completedResult.get()
            return
        }
        if Task.isCancelled {
            if waiters.isEmpty { task?.cancel() }
            throw CancellationError()
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let completedResult {
                    continuation.resume(with: completedResult)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if waiters.isEmpty { task?.cancel() }
                    return
                }
                waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiterID)
            }
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let continuation = waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        if waiters.isEmpty {
            task?.cancel()
        }
    }
}
