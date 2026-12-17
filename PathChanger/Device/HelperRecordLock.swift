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
/// cancellation cannot cut them short; they are bounded at about one second.
enum CancelledCommandReconciliation {
    static let attempts = 10
    static let spacingNanoseconds: UInt64 = 100_000_000

    static func recordedResponse(
        deviceID: String,
        requestID: UUID,
        generation: UInt64,
        readRecord: @escaping @Sendable () async -> ManagedLocationHelperRecord?,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> PersistentBridgeWireResponse? {
        await Task {
            for attempt in 0..<attempts {
                if attempt > 0 { await sleep(spacingNanoseconds) }
                if let result = await readRecord()?.recordedResult(
                    deviceID: deviceID, requestID: requestID, generation: generation
                ) {
                    return try? result.wireResponse()
                }
            }
            return nil
        }.value
    }
}
