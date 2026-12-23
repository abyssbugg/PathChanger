//
//  Logger.swift
//  PathChanger
//
//  Enhanced structured logging utility with file logging support
//

import Darwin
import Foundation
import os.log

// MARK: - Log Metadata

/// Structured metadata for log entries
struct LogMetadata: Codable, Sendable {
    let sessionId: String?
    let deviceUDID: String?
    let iosVersion: String?
    let operationType: String?
    let additionalInfo: [String: String]?

    init(
        sessionId: String? = nil,
        deviceUDID: String? = nil,
        iosVersion: String? = nil,
        operationType: String? = nil,
        additionalInfo: [String: String]? = nil
    ) {
        self.sessionId = sessionId
        self.deviceUDID = deviceUDID
        self.iosVersion = iosVersion
        self.operationType = operationType
        self.additionalInfo = additionalInfo
    }

    static let empty = LogMetadata()

    /// Returns formatted metadata string for logging
    var formatted: String {
        var parts: [String] = []
        if let sessionId = sessionId {
            parts.append("session=\(sessionId)")
        }
        if let deviceUDID = deviceUDID {
            // Truncate UDID for privacy in logs
            let truncated = String(deviceUDID.prefix(8)) + "..."
            parts.append("device=\(truncated)")
        }
        if let iosVersion = iosVersion {
            parts.append("ios=\(iosVersion)")
        }
        if let operationType = operationType {
            parts.append("op=\(operationType)")
        }
        if let additionalInfo = additionalInfo {
            for (key, value) in additionalInfo.sorted(by: { $0.key < $1.key }) {
                parts.append("\(key)=\(value)")
            }
        }
        return parts.isEmpty ? "" : "[\(parts.joined(separator: ", "))]"
    }
}

// MARK: - Log Entry

/// Represents a single log entry for file logging
struct LogEntry: Codable, Sendable {
    let timestamp: Date
    let level: String
    let category: String
    let message: String
    let metadata: LogMetadata?

    var formattedLine: String {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = dateFormatter.string(from: timestamp)
        let meta = metadata?.formatted ?? ""
        let metaStr = meta.isEmpty ? "" : " \(meta)"
        return "[\(ts)] [\(level.uppercased())] [\(category)]\(metaStr) \(message)"
    }
}

// MARK: - File Logger

/// File-based logger with rotation support
actor FileLogger {
    static let shared = FileLogger()

    /// Lock-protected mirror of `isEnabled` readable without an actor hop, so
    /// `Logger` can skip enqueueing onto the file-log stream when file logging is off (F-09 / BL-018).
    final class EnabledFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false

        var value: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                storage = newValue
                lock.unlock()
            }
        }
    }

    let enabledFlag = EnabledFlag()

    /// Synchronous read of the file-logging gate (F-09).
    nonisolated var isEnabledSnapshot: Bool { enabledFlag.value }

    private let logDirectory: URL
    private let maxLogAge: TimeInterval
    private let maxLogSize: Int
    private let now: () -> Date
    private var currentLogFile: URL?
    private var currentLogDate: String?
    private var fileHandle: FileHandle?
    private var isEnabled: Bool = false

    init(
        logDirectory: URL? = nil,
        maxLogSize: Int = 10 * 1024 * 1024,
        maxLogAge: TimeInterval = 7 * 24 * 60 * 60,
        now: @escaping () -> Date = { Date() }
    ) {
        if let logDirectory {
            self.logDirectory = logDirectory
        } else if AppRuntimeEnvironment.isHostingTests {
            // F-18: the test host never creates directories under the user's real
            // ~/Library. A per-run temp dir keeps the same path shape (the suffix
            // still ends in Library/Logs/PathChanger) so log-path assertions hold.
            self.logDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "PathChangerTestLogs-\(UUID().uuidString)/Library/Logs/PathChanger",
                    isDirectory: true
                )
        } else {
            let appSupport = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            self.logDirectory = appSupport.appendingPathComponent("Logs/PathChanger", isDirectory: true)
        }
        self.maxLogSize = maxLogSize
        self.maxLogAge = maxLogAge
        self.now = now

        prepareLogDirectory()
    }

    /// Create the log directory if needed and enforce owner-only permissions (F-09):
    /// logs can contain device identifiers and user paths, so 0700/0600 regardless
    /// of the process umask. Nonisolated: touches only the immutable `logDirectory`.
    private nonisolated func prepareLogDirectory() {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logDirectory.path)
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        enabledFlag.value = enabled
        if enabled {
            prepareLogDirectory()
            rotateLogsIfNeeded()
            openCurrentLogFile()
        } else {
            closeLogFile()
        }
    }

    func getEnabled() -> Bool {
        return isEnabled
    }

    func write(_ entry: LogEntry) {
        guard isEnabled else { return }

        let line = entry.formattedLine + "\n"
        guard let data = line.data(using: .utf8) else { return }

        prepareFileForWrite()

        guard let handle = fileHandle else { return }
        do {
            // F-09: throwing write — the deprecated `write(_:)` raised NSException
            // on disk-full and could crash the process.
            try handle.write(contentsOf: data)
        } catch {
            // Disk full / I/O error: drop the handle so the next write reopens
            // (and rotates) instead of repeatedly hitting the same failure.
            closeLogFile()
        }
    }

    /// Daily rollover + size-based rotation + lazy open, run before every write (F-09).
    private func prepareFileForWrite() {
        let today = Self.dayString(for: now())
        if currentLogDate != today {
            // Calendar day changed: roll to the new day's file and sweep retention.
            // openCurrentLogFile records currentLogDate itself.
            closeLogFile()
            openCurrentLogFile(day: today)
            rotateLogsIfNeeded()
        } else if fileHandle == nil {
            openCurrentLogFile(day: today)
        }

        if let handle = fileHandle,
           let offset = try? handle.offset(),
           offset >= UInt64(maxLogSize) {
            rotateCurrentFileForSize()
        }
    }

    /// Move the oversized current file aside and open a fresh one for the same day.
    private func rotateCurrentFileForSize() {
        guard let current = currentLogFile else { return }
        let day = currentLogDate ?? Self.dayString(for: now())
        closeLogFile()

        let fileManager = FileManager.default
        let baseName = current.deletingPathExtension().lastPathComponent
        let stamp = Self.stampString(for: now())
        var candidate = logDirectory.appendingPathComponent("\(baseName)-\(stamp).log")
        var suffix = 1
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = logDirectory.appendingPathComponent("\(baseName)-\(stamp)-\(suffix).log")
            suffix += 1
        }
        if (try? fileManager.moveItem(at: current, to: candidate)) == nil {
            // Could not move aside: remove the oversized file rather than grow it forever.
            try? fileManager.removeItem(at: current)
        }

        openCurrentLogFile(day: day)
        rotateLogsIfNeeded()
    }

    private static func dayString(for date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private static func stampString(for date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )
        return String(
            format: "%04d%02d%02d-%02d%02d%02d",
            components.year ?? 0, components.month ?? 0, components.day ?? 0,
            components.hour ?? 0, components.minute ?? 0, components.second ?? 0
        )
    }

    func getLogDirectory() -> URL {
        return logDirectory
    }

    func exportLogs() async -> URL? {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        ) else {
            return nil
        }

        // Only copy regular non-symlink `.log` files so symlinks/directories cannot be
        // followed or chmod'd out-of-band (BL-018).
        let logFiles = files.filter { url in
            guard url.pathExtension == "log",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
                return false
            }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        guard !logFiles.isEmpty else { return nil }

        // F-09 / BL-018: create `exportRoot` exclusively with 0700 first (no intermediate
        // default-umask window in $TMPDIR), then `exportDir` exclusively with 0700, and
        // fail closed if any copy or 0600 chmod fails.
        let exportRoot = fileManager.temporaryDirectory
            .appendingPathComponent("PathChanger-LogExport-\(UUID().uuidString)", isDirectory: true)
        let exportDir = exportRoot.appendingPathComponent("PathChanger-Logs", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: exportRoot,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return nil
        }

        do {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exportRoot.path)
            try fileManager.createDirectory(
                at: exportDir,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exportDir.path)

            for file in logFiles {
                let dest = exportDir.appendingPathComponent(file.lastPathComponent)
                try Self.copyRegularFileOwnerOnly(from: file, to: dest)
            }
        } catch {
            try? fileManager.removeItem(at: exportRoot)
            return nil
        }

        let archiveURL = exportRoot
            .appendingPathComponent("PathChanger-Logs-\(UUID().uuidString).zip")

        // F-09: BoundedProcessRunner supplies the deadline, output cap, hardened
        // environment and explicit exit status the bare Process lacked.
        let result = await BoundedProcessRunner(timeout: 30).run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--keepParent", exportDir.path, archiveURL.path]
        )

        // Cleanup staging directory
        try? fileManager.removeItem(at: exportDir)

        guard result.succeeded, fileManager.fileExists(atPath: archiveURL.path) else {
            try? fileManager.removeItem(at: exportRoot)
            return nil
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        } catch {
            try? fileManager.removeItem(at: exportRoot)
            return nil
        }
        return archiveURL
    }

    private static func copyRegularFileOwnerOnly(from source: URL, to destination: URL) throws {
        let srcFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard srcFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(srcFD) }
        var fileStat = stat()
        guard fstat(srcFD, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EINVAL) }
        let dstFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(dstFD) }
        guard fchmod(dstFD, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        try copyDescriptorBytes(from: srcFD, to: dstFD)
    }

    private static func copyDescriptorBytes(from srcFD: Int32, to dstFD: Int32) throws {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(srcFD, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try writeAllBytes(buffer, count: count, to: dstFD)
        }
    }

    private static func writeAllBytes(_ buffer: [UInt8], count: Int, to dstFD: Int32) throws {
        var offset = 0
        while offset < count {
            let wrote = buffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(dstFD, base.advanced(by: offset), count - offset)
            }
            if wrote < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard wrote > 0 else { throw POSIXError(.EIO) }
            offset += wrote
        }
    }

    private func openCurrentLogFile(day: String? = nil) {
        let dayString = day ?? Self.dayString(for: now())
        let logFile = logDirectory.appendingPathComponent("PathChanger-\(dayString).log")

        currentLogFile = logFile
        currentLogDate = dayString

        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: logFile.path) {
            fileManager.createFile(atPath: logFile.path, contents: nil)
        }
        // F-09: owner-only log files regardless of umask.
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)

        fileHandle = try? FileHandle(forWritingTo: logFile)
        if let handle = fileHandle {
            _ = try? handle.seekToEnd()
        }
    }

    private func closeLogFile() {
        if let handle = fileHandle {
            try? handle.close()
        }
        fileHandle = nil
        currentLogFile = nil
    }

    /// Retention sweep (F-09): drop logs older than `maxLogAge`, then bound the
    /// total retained bytes to `5 * maxLogSize`, evicting oldest first.
    private func rotateLogsIfNeeded() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey]) else {
            return
        }

        let nowDate = now()
        var kept: [(url: URL, created: Date, size: Int)] = []

        for file in files where file.pathExtension == "log" {
            guard let attributes = try? fileManager.attributesOfItem(atPath: file.path) else {
                continue
            }
            let creationDate = attributes[.creationDate] as? Date ?? .distantPast
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0

            // Age bound: remove logs older than maxLogAge.
            if nowDate.timeIntervalSince(creationDate) > maxLogAge {
                try? fileManager.removeItem(at: file)
                continue
            }
            kept.append((file, creationDate, size))
        }

        // Size bound: cap total retained bytes, evicting oldest first.
        var totalBytes = kept.reduce(0) { $0 + $1.size }
        let byteBudget = maxLogSize * 5
        for entry in kept.sorted(by: { $0.created < $1.created }) where totalBytes > byteBudget {
            try? fileManager.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }
}

// MARK: - Repeat Suppression

/// Keeps a failure that repeats at the update rate (the joystick retrying every tick)
/// from writing one line per tick. Pure and clock-injected so it can be tested.
///
/// The first occurrence for a key passes. Identical messages for the same key within
/// `window` seconds of the last emitted line are counted, not emitted. The next emitted
/// line carries "(repeated N times)", N being the identical lines suppressed since the
/// last emitted one: a changed message first emits that summary for the old message,
/// and the same message after the window emits itself with the count. A success ends
/// the run (`end(key:)`): the pending count is written and reset, but the window anchor
/// stays, so a flapping link (failure, success, failure) still writes one line per
/// window. Every suppressed line is reported by a later summary.
struct LogRepeatSuppressor {
    let window: TimeInterval
    private struct Entry {
        var message: String
        var lastEmitted: Date
        var suppressed: Int
    }
    private var entries: [String: Entry] = [:]

    init(window: TimeInterval = 5) {
        self.window = window
    }

    /// The lines to emit now for `message` under `key` (none, one or two).
    mutating func lines(for message: String, key: String, now: Date = Date()) -> [String] {
        guard var entry = entries[key] else {
            entries[key] = Entry(message: message, lastEmitted: now, suppressed: 0)
            return [message]
        }
        if entry.message == message {
            if now.timeIntervalSince(entry.lastEmitted) < window {
                entry.suppressed += 1
                entries[key] = entry
                return []
            }
            let line = Self.withCount(message, entry.suppressed)
            entries[key] = Entry(message: message, lastEmitted: now, suppressed: 0)
            return [line]
        }
        var lines: [String] = []
        if entry.suppressed > 0 {
            lines.append(Self.withCount(entry.message, entry.suppressed))
        }
        lines.append(message)
        entry = Entry(message: message, lastEmitted: now, suppressed: 0)
        entries[key] = entry
        return lines
    }

    /// The run for `key` ended (the operation succeeded): the summary of identical lines
    /// suppressed since the last emitted one, if any. The count resets to 0 but the
    /// window anchor (message and time last emitted) stays, so on a flapping link an
    /// identical failure inside the window is still counted, and reported by the next
    /// summary; a failure after the window passes at once.
    mutating func end(key: String) -> [String] {
        guard var entry = entries[key], entry.suppressed > 0 else { return [] }
        let summary = Self.withCount(entry.message, entry.suppressed)
        entry.suppressed = 0
        entries[key] = entry
        return [summary]
    }

    private static func withCount(_ message: String, _ suppressed: Int) -> String {
        suppressed > 0 ? "\(message) (repeated \(suppressed) times)" : message
    }
}

/// The level a repeat-suppressed line was written at, so its summary keeps it.
enum LogRepeatLevel: Sendable {
    case error
    case info
}

/// The process-wide suppressor behind `Logger.error(_:category:repeatKey:)`.
final class SharedLogRepeatSuppressor: @unchecked Sendable {
    static let shared = SharedLogRepeatSuppressor()
    private let lock = NSLock()
    private var suppressor = LogRepeatSuppressor()
    private var levels: [String: LogRepeatLevel] = [:]

    func lines(for message: String, key: String, level: LogRepeatLevel = .error) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        levels[key] = level
        return suppressor.lines(for: message, key: key)
    }

    /// The pending summary for `key` and the level its lines were written at.
    /// The key's level is kept with its window anchor.
    func end(key: String) -> (lines: [String], level: LogRepeatLevel?) {
        lock.lock()
        defer { lock.unlock() }
        let lines = suppressor.end(key: key)
        return (lines, lines.isEmpty ? nil : levels[key])
    }
}

// MARK: - Redaction

enum LogRedaction {
    // 8 hex + '-' + 16 hex (iOS 17+ UDID) or 40 hex (legacy UDID), as whole tokens.
    // A standard UUID (8-4-4-4-12) does not match: its first group is followed by 4 hex.
    private static let deviceIdentifierPattern = try! NSRegularExpression(
        pattern: "(?<![0-9A-Fa-f-])(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40})(?![0-9A-Fa-f-])"
    )

    /// Shortens UDID-shaped tokens in helper/provider text to their first 8 characters
    /// plus "…": modern UDIDs (8 hex, '-', 16 hex) and 40-hex legacy UDIDs.
    static func redactingDeviceIdentifiers(_ text: String) -> String {
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in deviceIdentifierPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += source.substring(with: NSRange(location: match.range.location, length: 8)) + "…"
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    // MARK: - F-09 central redaction

    /// Marker substituted for redacted sensitive values.
    static let redactedMarker = "[redacted]"

    /// `additionalInfo` keys whose values are coordinates and are replaced wholesale.
    private static let coordinateKeys: Set<String> = [
        "lat", "latitude", "lon", "lng", "long", "longitude"
    ]

    /// Whether an `additionalInfo` key holds a coordinate value.
    static func isCoordinateKey(_ key: String) -> Bool {
        coordinateKeys.contains(key.lowercased())
    }

    // Key=value secrets: bearer tokens handled separately; these cover
    // api_key/token/secret/password style assignments. The key and separator
    // survive; the value becomes the marker.
    private static let secretAssignmentPattern = try! NSRegularExpression(
        pattern: "(?i)\\b((?:api[_-]?key|apikey|access[_-]?token|auth[_-]?token|authorization|secret|password|passwd|token)\\s*[=:]\\s*)\"?[^\\s\",}]{8,}\"?"
    )

    // "Bearer <credential>" — the scheme word stays, the credential does not.
    private static let bearerPattern = try! NSRegularExpression(
        pattern: "(?i)\\b(bearer\\s+)[A-Za-z0-9._~+/=-]{8,}"
    )

    private static let emailPattern = try! NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"
    )

    // MAC address: six hex pairs separated by colons.
    private static let macPattern = try! NSRegularExpression(
        pattern: "\\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\\b"
    )

    // IPv6, full form: at least four colon-separated hex groups.
    private static let ipv6FullPattern = try! NSRegularExpression(
        pattern: "(?<![0-9A-Za-z:])(?:[0-9A-Fa-f]{1,4}:){3,7}[0-9A-Fa-f]{1,4}(?![0-9A-Za-z:])"
    )

    // IPv6, compressed "::" form. The head before "::" is optional so "::1"
    // (loopback) matches; the trailing hex lookahead keeps a bare "::" in prose
    // from being eaten. Requires at least one hex digit on either side of "::".
    private static let ipv6CompressedPattern = try! NSRegularExpression(
        pattern: "(?<![0-9A-Za-z:])(?=[0-9A-Fa-f:]*[0-9A-Fa-f])(?:(?:[0-9A-Fa-f]{1,4}:){0,7}[0-9A-Fa-f]{1,4})?::(?:[0-9A-Fa-f]{1,4}:){0,7}[0-9A-Fa-f]{0,4}(?![0-9A-Za-z:])"
    )

    // IPv4 with real octet ranges.
    private static let ipv4Pattern = try! NSRegularExpression(
        pattern: "\\b(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\b"
    )

    // Home-directory paths: keep the shape, hide the account name.
    private static let homePathPattern = try! NSRegularExpression(
        pattern: "(/(?:Users|home))/[^/\\s\"']+"
    )

    // Coordinate key=value / key: value pairs (latitude, longitude, lat, lon, ...).
    private static let coordinatePattern = try! NSRegularExpression(
        pattern: "(?i)\\b((?:latitude|longitude|lat|lon|lng|long)\\s*[:=]\\s*)-?\\d{1,3}(?:\\.\\d+)?"
    )

    // Parenthesized decimal pairs — the common "(lat, lon)" log format. Requires
    // parentheses AND two decimals so version strings and bare numbers survive.
    private static let coordinatePairPattern = try! NSRegularExpression(
        pattern: "\\(\\s*-?\\d{1,3}\\.\\d+\\s*,\\s*-?\\d{1,3}\\.\\d+\\s*\\)"
    )

    // Bare decimal coordinate pairs ("35.6762, 139.6503", "-33.8688,151.2093",
    // "+35.6762, +139.6503", sentence-ending "35.6762, 139.6503.") — BL-018.
    // Bounds latitude (-90..90) and longitude (-180..180) with >=2 fractional digits,
    // single-line separator, and token boundaries so versions (11.49.1, 17.4),
    // timestamps (10:20:30.45, 50.60), hyphenated tokens, and unit suffixes survive.
    private static let bareCoordinatePairPattern: NSRegularExpression = {
        do {
            return try NSRegularExpression(
                pattern: "(?<![\\w.+-])(?<!\\d:)(?:[+-]?(?:90\\.0{2,}|[0-8]?\\d\\.\\d{2,}))[ \\t]*,[ \\t]*(?:[+-]?(?:180\\.0{2,}|(?:1[0-7]\\d|[0-9]?\\d)\\.\\d{2,}))(?![\\w:%-])(?!\\.\\d)"
            )
        } catch {
            preconditionFailure("Invalid bareCoordinatePairPattern regex: \(error)")
        }
    }()

    /// Replace every match of `pattern` in `text` with `replacement`, copying
    /// unmatched spans verbatim. `keepGroup1` re-emits capture group 1 (the
    /// key/prefix) before the replacement so "latitude: 35.6" becomes
    /// "latitude: [redacted]". Manual substring splicing avoids
    /// `stringByReplacingMatches` template pitfalls.
    private static func replacing(
        _ pattern: NSRegularExpression,
        in text: String,
        replacement: String,
        keepGroup1: Bool = false
    ) -> String {
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        var result = ""
        var cursor = 0
        for match in pattern.matches(in: text, range: fullRange) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if keepGroup1, match.numberOfRanges > 1 {
                result += source.substring(with: match.range(at: 1))
            }
            result += replacement
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    /// Central redaction applied to every log line before os_log and file output (F-09).
    /// Covers device UDIDs, coordinates, IPs (v4/v6), MAC addresses, email addresses,
    /// bearer tokens and key=value secrets, and home-directory paths.
    static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        // Secrets first so a credential containing IP/UDID-shaped fragments is
        // removed whole rather than partially.
        result = replacing(secretAssignmentPattern, in: result, replacement: redactedMarker, keepGroup1: true)
        result = replacing(bearerPattern, in: result, replacement: redactedMarker, keepGroup1: true)
        result = replacing(emailPattern, in: result, replacement: redactedMarker)
        result = replacing(macPattern, in: result, replacement: redactedMarker)
        result = replacing(ipv6CompressedPattern, in: result, replacement: redactedMarker)
        result = replacing(ipv6FullPattern, in: result, replacement: redactedMarker)
        result = replacing(ipv4Pattern, in: result, replacement: redactedMarker)
        result = replacing(homePathPattern, in: result, replacement: "/\(redactedMarker)", keepGroup1: true)
        result = replacing(coordinatePairPattern, in: result, replacement: redactedMarker)
        result = replacing(bareCoordinatePairPattern, in: result, replacement: redactedMarker)
        result = replacing(coordinatePattern, in: result, replacement: redactedMarker, keepGroup1: true)
        // UDIDs last: they keep their 8-character prefix per the existing contract.
        result = redactingDeviceIdentifiers(result)
        return result
    }
}

// MARK: - Logger

/// Centralized logging for PathChanger with structured metadata support
enum Logger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.pathchanger"

    private static let general = OSLog(subsystem: subsystem, category: "general")
    private static let session = OSLog(subsystem: subsystem, category: "session")
    private static let map = OSLog(subsystem: subsystem, category: "map")
    private static let device = OSLog(subsystem: subsystem, category: "device")
    private static let security = OSLog(subsystem: subsystem, category: "security")
    private static let performance = OSLog(subsystem: subsystem, category: "performance")
    private static let network = OSLog(subsystem: subsystem, category: "network")

    /// Current session ID for correlation (lock-protected across concurrent callers — BL-018).
    private static let sessionIdLock = NSLock()
    private static var _sessionId: String = UUID().uuidString
    static var sessionId: String {
        get { sessionIdLock.withLock { _sessionId } }
        set { sessionIdLock.withLock { _sessionId = newValue } }
    }

    // MARK: - Log Levels with Metadata

    static func debug(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let sanitized = sanitize(message, metadata: metadata)
        // F-09: private in the unified log; the payload is centrally redacted.
        os_log(.debug, log: category.log, "%{private}@", osLogText(message: sanitized.message, metadata: sanitized.metadata))
        writeToFile(level: "debug", category: category.name, message: sanitized.message, metadata: sanitized.metadata)
    }

    static func info(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let sanitized = sanitize(message, metadata: metadata)
        os_log(.info, log: category.log, "%{private}@", osLogText(message: sanitized.message, metadata: sanitized.metadata))
        writeToFile(level: "info", category: category.name, message: sanitized.message, metadata: sanitized.metadata)
    }

    static func error(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let sanitized = sanitize(message, metadata: metadata)
        os_log(.error, log: category.log, "%{private}@", osLogText(message: sanitized.message, metadata: sanitized.metadata))
        writeToFile(level: "error", category: category.name, message: sanitized.message, metadata: sanitized.metadata)
    }

    static func fault(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let sanitized = sanitize(message, metadata: metadata)
        os_log(.fault, log: category.log, "%{private}@", osLogText(message: sanitized.message, metadata: sanitized.metadata))
        writeToFile(level: "fault", category: category.name, message: sanitized.message, metadata: sanitized.metadata)
    }

    // MARK: - Repeat-Suppressed Logging

    /// For a line a loop can repeat at its update rate (the location apply path): an
    /// identical line for the same key within 5 s is counted instead of written.
    static func error(_ message: String, category: Category = .general, repeatKey: String) {
        for line in SharedLogRepeatSuppressor.shared.lines(for: message, key: repeatKey) {
            error(line, category: category)
        }
    }

    static func info(_ message: String, category: Category = .general, repeatKey: String) {
        for line in SharedLogRepeatSuppressor.shared.lines(for: message, key: repeatKey, level: .info) {
            info(line, category: category)
        }
    }

    /// The operation behind `key` succeeded: write the count of lines still suppressed
    /// (at the level they were written at) and reset it. The 5 s window stays anchored,
    /// so an identical failure right after a success is counted, not written.
    /// Writes nothing when nothing was suppressed. Cheap enough for every success.
    static func endRepeats(key: String, category: Category = .general) {
        let ended = SharedLogRepeatSuppressor.shared.end(key: key)
        for line in ended.lines {
            switch ended.level ?? .error {
            case .error: error(line, category: category)
            case .info: info(line, category: category)
            }
        }
    }

    // MARK: - Performance Logging

    /// Log a performance metric with timing
    static func performance(_ operation: String, duration: TimeInterval, category: Category = .performance, metadata: LogMetadata? = nil) {
        let message = "\(operation) completed in \(String(format: "%.3f", duration * 1000))ms"
        var enriched = enrichMetadata(metadata)
        var additionalInfo = enriched.additionalInfo ?? [:]
        additionalInfo["duration_ms"] = String(format: "%.3f", duration * 1000)
        additionalInfo["operation"] = operation
        enriched = LogMetadata(
            sessionId: enriched.sessionId,
            deviceUDID: enriched.deviceUDID,
            iosVersion: enriched.iosVersion,
            operationType: enriched.operationType ?? operation,
            additionalInfo: additionalInfo
        )
        info(message, category: category, metadata: enriched)
    }

    // MARK: - Convenience Methods

    /// Log with device context
    static func debug(_ message: String, category: Category = .general, deviceUDID: String?, operation: String? = nil) {
        debug(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, operationType: operation))
    }

    static func info(_ message: String, category: Category = .general, deviceUDID: String?, operation: String? = nil) {
        info(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, operationType: operation))
    }

    static func error(_ message: String, category: Category = .general, deviceUDID: String?, operation: String? = nil) {
        error(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, operationType: operation))
    }

    /// Log with device context including iOS version
    static func debug(_ message: String, category: Category = .general, deviceUDID: String?, iosVersion: String?, operation: String? = nil) {
        debug(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, iosVersion: iosVersion, operationType: operation))
    }

    static func info(_ message: String, category: Category = .general, deviceUDID: String?, iosVersion: String?, operation: String? = nil) {
        info(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, iosVersion: iosVersion, operationType: operation))
    }

    static func error(_ message: String, category: Category = .general, deviceUDID: String?, iosVersion: String?, operation: String? = nil) {
        error(message, category: category, metadata: LogMetadata(deviceUDID: deviceUDID, iosVersion: iosVersion, operationType: operation))
    }

    // MARK: - File Logging Control

    /// Enable or disable file logging
    static func setFileLoggingEnabled(_ enabled: Bool) {
        Task {
            await FileLogger.shared.setEnabled(enabled)
        }
    }

    /// Check if file logging is enabled
    static func isFileLoggingEnabled() async -> Bool {
        await FileLogger.shared.getEnabled()
    }

    /// Export logs to a zip file for support
    static func exportLogs() async -> URL? {
        await FileLogger.shared.exportLogs()
    }

    /// Get the log directory path
    static func getLogDirectory() async -> URL {
        await FileLogger.shared.getLogDirectory()
    }

    /// F-09: the exact redacted string handed to `os_log` for these inputs —
    /// exposed for tests so the unified-log-bound payload is verifiable.
    static func unifiedLogMessage(_ message: String, metadata: LogMetadata? = nil) -> String {
        let sanitized = sanitize(message, metadata: metadata)
        return osLogText(message: sanitized.message, metadata: sanitized.metadata)
    }

    /// Start a new logging session
    static func startNewSession() {
        sessionId = UUID().uuidString
        info("New logging session started", category: .general)
    }

    // MARK: - Private Helpers

    private static func enrichMetadata(_ metadata: LogMetadata?) -> LogMetadata {
        LogMetadata(
            sessionId: metadata?.sessionId ?? sessionId,
            deviceUDID: metadata?.deviceUDID,
            iosVersion: metadata?.iosVersion,
            operationType: metadata?.operationType,
            additionalInfo: metadata?.additionalInfo
        )
    }

    private static func formatMessage(_ message: String, metadata: LogMetadata) -> String {
        let metaStr = metadata.formatted
        return metaStr.isEmpty ? message : "\(metaStr) \(message)"
    }

    /// F-09: redact the message and metadata once; both the unified log and the
    /// file log consume these sanitized values.
    private static func sanitize(_ message: String, metadata: LogMetadata?) -> (message: String, metadata: LogMetadata) {
        let enriched = enrichMetadata(metadata)
        return (LogRedaction.redact(message), redactMetadata(enriched))
    }

    /// Final redaction sweep over the formatted os_log payload — catches sensitive
    /// values that only appear once metadata and message are joined (F-09).
    private static func osLogText(message: String, metadata: LogMetadata) -> String {
        LogRedaction.redact(formatMessage(message, metadata: metadata))
    }

    /// Redact metadata fields and `additionalInfo` values; coordinate-keyed values
    /// are replaced wholesale (F-09).
    private static func redactMetadata(_ metadata: LogMetadata) -> LogMetadata {
        func redacted(_ value: String?) -> String? {
            value.map(LogRedaction.redact)
        }
        var info: [String: String]? = nil
        if let additional = metadata.additionalInfo {
            var redactedInfo: [String: String] = [:]
            redactedInfo.reserveCapacity(additional.count)
            for (key, value) in additional {
                redactedInfo[key] = LogRedaction.isCoordinateKey(key)
                    ? LogRedaction.redactedMarker
                    : LogRedaction.redact(value)
            }
            info = redactedInfo
        }
        return LogMetadata(
            sessionId: redacted(metadata.sessionId),
            deviceUDID: redacted(metadata.deviceUDID),
            iosVersion: redacted(metadata.iosVersion),
            operationType: redacted(metadata.operationType),
            additionalInfo: info
        )
    }

    /// Single bounded FIFO consumer for file logging (BL-018): replaces per-line unstructured
    /// `Task` spawning with one long-lived consumer and a 512-entry newest-wins buffer.
    private static let fileLogQueue: AsyncStream<LogEntry>.Continuation = {
        let (stream, continuation) = AsyncStream<LogEntry>.makeStream(
            bufferingPolicy: .bufferingNewest(512)
        )
        Task.detached(priority: .utility) {
            for await entry in stream {
                await FileLogger.shared.write(entry)
            }
        }
        return continuation
    }()

    private static func writeToFile(level: String, category: String, message: String, metadata: LogMetadata) {
        // F-09 / BL-018: skip enqueueing entirely when file logging is disabled; when enabled,
        // yield synchronously into the single bounded consumer stream instead of spawning a Task per line.
        guard FileLogger.shared.isEnabledSnapshot else { return }
        let entry = LogEntry(
            timestamp: Date(),
            level: level,
            category: category,
            message: message,
            metadata: metadata
        )
        _ = fileLogQueue.yield(entry)
    }

    // MARK: - Categories

    enum Category: String, CaseIterable {
        case general
        case session
        case map
        case device
        case security
        case performance
        case network

        var log: OSLog {
            switch self {
            case .general: return Logger.general
            case .session: return Logger.session
            case .map: return Logger.map
            case .device: return Logger.device
            case .security: return Logger.security
            case .performance: return Logger.performance
            case .network: return Logger.network
            }
        }

        var name: String { rawValue }
    }
}

extension PersistentLocationBridge {
    /// A failed command's line, with UDID-shaped tokens redacted. set_location failures
    /// are repeat-suppressed: the joystick retries at its update rate.
    static func logCommandFailure(_ command: String, _ text: String) {
        let line = "[PersistentBridge] \(command) failed: " + LogRedaction.redactingDeviceIdentifiers(text)
        if command == "set_location" {
            Logger.error(line, category: .device, repeatKey: "PersistentBridge.set_location")
        } else {
            Logger.error(line, category: .device)
        }
    }
}
