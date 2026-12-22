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

/// Arrays of JSON objects in command output that mixes them with log lines, found bracket-aware: a "]" inside a
/// string or before any "[" never ends an array, so malformed output degrades to no array, never a range trap
/// (F-14, AUDIT-02). A neutral home, so TunneldManager and DeviceManager share one parser without depending on
/// each other (PR 11 review).
enum JSONObjectArrayScanner {
    /// The arrays of objects found, in order, and whether the whole output was read. A scan that ran out of its work
    /// budget (`isComplete == false`) is unreadable output (PR 11 review).
    struct Scan {
        let arrays: [[[String: Any]]]
        let isComplete: Bool
    }

    /// Steps of work allowed per byte of output, plus a fixed allowance: normal output needs about two per byte.
    static let workPerByte = 8
    static let workAllowance = 4096

    /// Every top-level `[...]` in `output` that parses as an array of objects, in order. A bracketed span that does
    /// not parse is searched again from just after its "[", so an array inside it is still found.
    static func arrays(in output: String) -> [[[String: Any]]] {
        scan(output).arrays
    }

    /// Reads `output` with work bounded linearly by its length (PR 11 review: every unclosed "[" used to rescan the
    /// rest of the output, so 1 MB of brackets stalled the main actor). Each "[" is paired once and remembered, and a
    /// span is parsed only when it can be an array of objects, so ordinary and bracket-flooded output finish well
    /// inside the budget. Output that would still need more work than `workLimit` (quoted brackets built so each
    /// one reads to the end) stops there and is reported incomplete, never as a missing phone.
    static func scan(_ output: String, workLimit: Int? = nil) -> Scan {
        let bytes = Array(output.utf8)
        var work = Work(remaining: workLimit ?? bytes.count * workPerByte + workAllowance)
        var pairs = BracketPairs()
        var found: [[[String: Any]]] = []
        var index = 0
        while index < bytes.count {
            guard work.spend(1) else { return Scan(arrays: found, isComplete: false) }
            guard bytes[index] == BracketPairs.open else {
                index += 1
                continue
            }
            if !pairs.knows(index), !pairs.pair(bytes, from: index, work: &work) {
                return Scan(arrays: found, isComplete: false)
            }
            if let close = pairs.close[index], opensObjectArray(bytes, at: index) {
                guard work.spend(close - index + 1) else { return Scan(arrays: found, isComplete: false) }
                if let array = try? JSONSerialization.jsonObject(with: Data(bytes[index...close])) as? [[String: Any]] {
                    found.append(array)
                    index = close + 1
                    continue
                }
            }
            index += 1
        }
        return Scan(arrays: found, isComplete: true)
    }

    /// Whether the "[" at `open` can start an array of objects: its next non-whitespace byte is "{" or "]".
    /// Whitespace runs after different "[" never overlap, so these checks are linear in total.
    private static func opensObjectArray(_ bytes: [UInt8], at open: Int) -> Bool {
        var index = open + 1
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            case UInt8(ascii: "{"), BracketPairs.close:
                return true
            default:
                return false
            }
        }
        return false
    }

    private struct Work {
        var remaining: Int

        mutating func spend(_ steps: Int) -> Bool {
            remaining -= steps
            return remaining >= 0
        }
    }

    /// The "]" that closes each "[", read from that "[" as outside a string and skipping brackets inside strings.
    /// Brackets are ASCII, and no byte of a multi-byte UTF-8 character is ASCII, so bytes are read directly.
    private struct BracketPairs {
        static let open = UInt8(ascii: "[")
        static let close = UInt8(ascii: "]")
        private(set) var close: [Int: Int] = [:]
        private var unclosed = Set<Int>()

        func knows(_ index: Int) -> Bool {
            close[index] != nil || unclosed.contains(index)
        }

        /// Pairs the "[" at `start` and every "[" this read meets outside a string. Read from a "[" outside a string
        /// the bytes after it read the same every time, so a "[" already paired is skipped to its "]", and one known
        /// never to close means nothing opened before it closes either. Returns false when the work ran out.
        mutating func pair(_ bytes: [UInt8], from start: Int, work: inout Work) -> Bool {
            var stack = [start]
            var strings = JSONStringReader()
            var index = start + 1
            while index < bytes.count {
                guard work.spend(1) else { return false }
                let byte = bytes[index]
                if !strings.isStructural(byte) {
                    index += 1
                    continue
                }
                if byte == Self.open {
                    if let known = close[index] {
                        index = known + 1
                        continue
                    }
                    if unclosed.contains(index) { break }
                    stack.append(index)
                } else if byte == Self.close {
                    close[stack.removeLast()] = index
                    if stack.isEmpty { return true }
                }
                index += 1
            }
            unclosed.formUnion(stack)
            return true
        }
    }
}

/// Tracks JSON strings byte by byte for `JSONObjectArrayScanner`: a byte is structural when it is outside a string
/// and is not a quote.
private struct JSONStringReader {
    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private var inString = false
    private var escaped = false

    mutating func isStructural(_ byte: UInt8) -> Bool {
        if escaped {
            escaped = false
        } else if inString {
            escaped = byte == Self.backslash
            inString = byte != Self.quote
        } else if byte == Self.quote {
            inString = true
        } else {
            return true
        }
        return false
    }
}
