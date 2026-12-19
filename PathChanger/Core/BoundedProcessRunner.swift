//
//  BoundedProcessRunner.swift
//  PathChanger
//
//  A subprocess run with the limits every untrusted-output boundary in the app keeps: a
//  deadline, a 1 MB output cap, the hardened `ProcessEnvironment`, an explicit exit
//  status, cancellation, and both pipe ends closed on every path. It never waits on the
//  caller's actor: the process is launched, read and reaped on a background thread.
//

import Darwin
import Foundation

/// The outcome of one bounded subprocess run.
struct BoundedProcessResult: Equatable, Sendable {
    enum Termination: Equatable, Sendable {
        /// The process exited on its own with this status.
        case exited(Int32)
        /// The deadline passed; the process was stopped.
        case timedOut
        /// The process wrote more than `BoundedProcessRunner.maxOutputBytes`; it was stopped.
        case outputLimitExceeded
        /// The calling task was cancelled; the process was stopped.
        case cancelled
        /// The process could not be started.
        case launchFailed(String)
    }

    let termination: Termination
    /// Standard output and standard error, interleaved, at most `maxOutputBytes`.
    let output: String

    /// True only for a zero exit status.
    var succeeded: Bool { termination == .exited(0) }

    /// A plain-language reason the run did not succeed, or nil when it did.
    var failureDescription: String? {
        termination.failureDescription
    }
}

/// The outcome of one bounded subprocess run whose standard streams were captured on
/// separate pipes. JSON protocols and version probes parse `stdout`; `stderr` carries
/// warnings and diagnostics that must never contaminate it (F-08).
struct BoundedSeparatedProcessResult: Equatable, Sendable {
    let termination: BoundedProcessResult.Termination
    /// Standard output only.
    let stdout: String
    /// Standard error only.
    let stderr: String

    /// True only for a zero exit status.
    var succeeded: Bool { termination == .exited(0) }

    /// A plain-language reason the run did not succeed, or nil when it did.
    var failureDescription: String? {
        termination.failureDescription
    }
}

extension BoundedProcessResult.Termination {
    /// A plain-language reason this termination is not a clean exit, or nil for `.exited(0)`.
    var failureDescription: String? {
        switch self {
        case .exited(0): return nil
        case .exited(let status): return "exited with status \(status)"
        case .timedOut: return "did not finish in time and was stopped"
        case .outputLimitExceeded: return "wrote more output than the 1 MB limit and was stopped"
        case .cancelled: return "was cancelled"
        case .launchFailed(let reason): return "could not start: \(reason)"
        }
    }
}

struct BoundedProcessRunner: Sendable {
    static let defaultTimeout: TimeInterval = 15
    /// Matches the other subprocess boundaries (`DevLocationBridge`, `TunneldManager`).
    static let maxOutputBytes = 1_048_576

    let timeout: TimeInterval

    init(timeout: TimeInterval = BoundedProcessRunner.defaultTimeout) {
        self.timeout = timeout
    }

    func run(executable: String, arguments: [String]) async -> BoundedProcessResult {
        let cancellation = CancellationFlag()
        let timeout = self.timeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.execute(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        cancellation: cancellation
                    ))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// The same bounded run as `run`, but standard output and standard error are captured
    /// on separate pipes so a consumer can parse stdout without stderr noise. Both pipes
    /// drain concurrently under the same deadline, output cap, and SIGTERM→SIGKILL stop.
    /// Additive API: `run(executable:arguments:)` is unchanged for existing callers.
    func runSeparatingStreams(
        executable: String,
        arguments: [String]
    ) async -> BoundedSeparatedProcessResult {
        let cancellation = CancellationFlag()
        let timeout = self.timeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.executeSeparated(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        cancellation: cancellation
                    ))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    // MARK: - Background execution

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    /// How often the read loop wakes to check the deadline and cancellation.
    private static let pollIntervalMilliseconds: Int32 = 50
    /// After the process exits, how long to keep draining output a child process may still
    /// hold open before giving up on it.
    private static let drainGraceSeconds: TimeInterval = 1
    /// After SIGTERM, how long to wait before SIGKILL.
    private static let terminateGraceSeconds: TimeInterval = 1

    /// Blocking; runs on a background queue only.
    private static func execute(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        cancellation: CancellationFlag
    ) -> BoundedProcessResult {
        guard !cancellation.isCancelled else {
            return BoundedProcessResult(termination: .cancelled, output: "")
        }

        let process = Process()
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        defer {
            // Drained or not, both ends close on every path (pipe-leak lesson, 2026-10-25).
            try? reader.close()
            try? pipe.fileHandleForWriting.close()
        }

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        process.environment = ProcessEnvironment.configured()

        do {
            try process.run()
        } catch {
            return BoundedProcessResult(termination: .launchFailed(error.localizedDescription), output: "")
        }
        // Only the child writes; without this the read end never sees end-of-file.
        try? pipe.fileHandleForWriting.close()

        let descriptor = reader.fileDescriptor
        let deadline = ContinuousClock.now.advanced(by: Self.deadlineDuration(seconds: timeout))
        var output = Data()
        var stopReason: BoundedProcessResult.Termination?
        var exitedAt: ContinuousClock.Instant?
        var buffer = [UInt8](repeating: 0, count: 65_536)

        readLoop: while true {
            if cancellation.isCancelled { stopReason = .cancelled; break }
            if ContinuousClock.now >= deadline { stopReason = .timedOut; break }
            if exitedAt == nil, !process.isRunning { exitedAt = ContinuousClock.now }
            if let exitedAt, exitedAt.duration(to: .now) >= .seconds(drainGraceSeconds) { break }

            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollDescriptor, 1, pollIntervalMilliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }

            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer[0..<count])
                if output.count > maxOutputBytes {
                    output = output.prefix(maxOutputBytes)
                    stopReason = .outputLimitExceeded
                    break readLoop
                }
            } else if count == 0 {
                break // End of file: every writer closed.
            } else if errno != EINTR && errno != EAGAIN {
                break
            }
        }

        let termination = reapProcess(
            process,
            deadline: deadline,
            cancellation: cancellation,
            stopReason: stopReason
        )

        let text = String(decoding: output, as: UTF8.self)
        return BoundedProcessResult(termination: termination, output: text)
    }

    /// Blocking variant of `runSeparatingStreams`; runs on a background queue only.
    /// Two pipes drain concurrently under one deadline so a chatty stderr can neither
    /// deadlock the stdout read nor contaminate it.
    private static func executeSeparated(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        cancellation: CancellationFlag
    ) -> BoundedSeparatedProcessResult {
        guard !cancellation.isCancelled else {
            return BoundedSeparatedProcessResult(termination: .cancelled, stdout: "", stderr: "")
        }

        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdoutReader = stdoutPipe.fileHandleForReading
        let stderrReader = stderrPipe.fileHandleForReading
        defer {
            // Both ends of both pipes close on every path (pipe-leak lesson, 2026-10-25).
            try? stdoutReader.close()
            try? stderrReader.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        }

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        process.environment = ProcessEnvironment.configured()

        do {
            try process.run()
        } catch {
            return BoundedSeparatedProcessResult(
                termination: .launchFailed(error.localizedDescription), stdout: "", stderr: "")
        }
        // Only the child writes; without this the read ends never see end-of-file.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let deadline = ContinuousClock.now.advanced(by: Self.deadlineDuration(seconds: timeout))
        var stdoutData = Data()
        var stderrData = Data()
        var stdoutDone = false
        var stderrDone = false
        var stopReason: BoundedProcessResult.Termination?
        var exitedAt: ContinuousClock.Instant?
        var buffer = [UInt8](repeating: 0, count: 65_536)

        readLoop: while !(stdoutDone && stderrDone) {
            if cancellation.isCancelled { stopReason = .cancelled; break }
            if ContinuousClock.now >= deadline { stopReason = .timedOut; break }
            if exitedAt == nil, !process.isRunning { exitedAt = ContinuousClock.now }
            if let exitedAt, exitedAt.duration(to: .now) >= .seconds(drainGraceSeconds) { break }

            var descriptors = [
                pollfd(fd: stdoutDone ? -1 : stdoutReader.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stderrDone ? -1 : stderrReader.fileDescriptor, events: Int16(POLLIN), revents: 0),
            ]
            let ready = descriptors.withUnsafeMutableBufferPointer { pointer in
                poll(pointer.baseAddress, nfds_t(pointer.count), pollIntervalMilliseconds)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }

            for index in descriptors.indices {
                let descriptor = descriptors[index]
                guard descriptor.revents != 0 else { continue }
                if descriptor.revents & Int16(POLLNVAL) != 0 {
                    if index == 0 { stdoutDone = true } else { stderrDone = true }
                    continue
                }
                let count = read(descriptor.fd, &buffer, buffer.count)
                if count > 0 {
                    if index == 0 {
                        stdoutData.append(contentsOf: buffer[0..<count])
                        if stdoutData.count > maxOutputBytes {
                            stdoutData = stdoutData.prefix(maxOutputBytes)
                            stopReason = .outputLimitExceeded
                            break readLoop
                        }
                    } else {
                        stderrData.append(contentsOf: buffer[0..<count])
                        if stderrData.count > maxOutputBytes {
                            stderrData = stderrData.prefix(maxOutputBytes)
                            stopReason = .outputLimitExceeded
                            break readLoop
                        }
                    }
                } else if count == 0 {
                    // End of file: every writer of this pipe closed.
                    if index == 0 { stdoutDone = true } else { stderrDone = true }
                } else if errno != EINTR && errno != EAGAIN {
                    if index == 0 { stdoutDone = true } else { stderrDone = true }
                }
            }
        }

        let termination = reapProcess(
            process,
            deadline: deadline,
            cancellation: cancellation,
            stopReason: stopReason
        )

        return BoundedSeparatedProcessResult(
            termination: termination,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    /// Waits for the process to exit within the deadline, escalating SIGTERM→SIGKILL,
    /// then reaps it. Returns the termination to report: the read loop's stop reason
    /// when one fired, otherwise the process's own exit status.
    private static func reapProcess(
        _ process: Process,
        deadline: ContinuousClock.Instant,
        cancellation: CancellationFlag,
        stopReason: BoundedProcessResult.Termination?
    ) -> BoundedProcessResult.Termination {
        var reason = stopReason
        if reason == nil {
            // End of file can arrive just before the process is reaped; wait for its exit
            // within the same deadline.
            while process.isRunning {
                if cancellation.isCancelled { reason = .cancelled; break }
                if ContinuousClock.now >= deadline { reason = .timedOut; break }
                usleep(10_000)
            }
        }
        if process.isRunning {
            stop(process)
        }
        process.waitUntilExit()
        return reason ?? .exited(process.terminationStatus)
    }

    /// SIGTERM, then SIGKILL if the process outlives the grace period. Only the process
    /// this runner launched is signalled.
    private static func stop(_ process: Process) {
        process.terminate()
        let killAt = ContinuousClock.now.advanced(by: .seconds(terminateGraceSeconds))
        while process.isRunning && ContinuousClock.now < killAt {
            usleep(20_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }
}

extension BoundedProcessRunner {
    /// No subprocess deadline is longer than a day.
    static let maximumDeadlineSeconds: TimeInterval = 86_400

    /// A timeout in seconds as the duration a monotonic deadline advances by (AUDIT-12).
    /// `Duration.seconds` traps on a value that is not finite or out of range, so a malformed
    /// timeout is clamped: infinite or too long is one day, negative or not a number is zero
    /// (PR 26 review).
    static func deadlineDuration(seconds: TimeInterval) -> Duration {
        guard !seconds.isNaN, seconds > 0 else { return .zero }
        return .seconds(min(seconds, maximumDeadlineSeconds))
    }
}
