//
//  Logger.swift
//  PathChanger
//
//  Enhanced structured logging utility with file logging support
//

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

    private let logDirectory: URL
    private let maxLogAge: TimeInterval = 7 * 24 * 60 * 60 // 7 days
    private let maxLogSize: Int = 10 * 1024 * 1024 // 10 MB
    private var currentLogFile: URL?
    private var fileHandle: FileHandle?
    private var isEnabled: Bool = false

    init() {
        if AppRuntimeEnvironment.isHostingTests {
            // F-18: the test host never creates directories under the user's real
            // ~/Library. A per-run temp dir keeps the same path shape (the suffix
            // still ends in Library/Logs/PathChanger) so log-path assertions hold.
            logDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "PathChangerTestLogs-\(UUID().uuidString)/Library/Logs/PathChanger",
                    isDirectory: true
                )
        } else {
            let appSupport = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            logDirectory = appSupport.appendingPathComponent("Logs/PathChanger", isDirectory: true)
        }

        // Create log directory if needed
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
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

        if fileHandle == nil {
            openCurrentLogFile()
        }

        fileHandle?.write(data)
    }

    func getLogDirectory() -> URL {
        return logDirectory
    }

    func exportLogs() -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.creationDateKey]) else {
            return nil
        }

        let logFiles = files.filter { $0.pathExtension == "log" }
        guard !logFiles.isEmpty else { return nil }

        // Create export archive
        let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("PathChanger-Logs-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        // Copy log files
        for file in logFiles {
            let dest = exportDir.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.copyItem(at: file, to: dest)
        }

        // Create zip archive
        let archivePath = FileManager.default.temporaryDirectory.appendingPathComponent("PathChanger-Logs.zip")
        try? FileManager.default.removeItem(at: archivePath)

        // Use ditto for zip creation
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", exportDir.path, archivePath.path]
        try? process.run()
        process.waitUntilExit()

        // Cleanup temp directory
        try? FileManager.default.removeItem(at: exportDir)

        return process.terminationStatus == 0 ? archivePath : nil
    }

    private func openCurrentLogFile() {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = dateFormatter.string(from: Date())
        let logFile = logDirectory.appendingPathComponent("PathChanger-\(dateString).log")

        currentLogFile = logFile

        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }

        fileHandle = try? FileHandle(forWritingTo: logFile)
        fileHandle?.seekToEndOfFile()
    }

    private func closeLogFile() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func rotateLogsIfNeeded() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey]) else {
            return
        }

        let now = Date()

        for file in files where file.pathExtension == "log" {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let creationDate = attributes[.creationDate] as? Date else {
                continue
            }

            // Remove logs older than maxLogAge
            if now.timeIntervalSince(creationDate) > maxLogAge {
                try? FileManager.default.removeItem(at: file)
            }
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

    /// Current session ID for correlation
    private static var _sessionId: String = UUID().uuidString
    static var sessionId: String {
        get { _sessionId }
        set { _sessionId = newValue }
    }

    // MARK: - Log Levels with Metadata

    static func debug(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let enrichedMetadata = enrichMetadata(metadata)
        let formattedMessage = formatMessage(message, metadata: enrichedMetadata)
        os_log(.debug, log: category.log, "%{public}@", formattedMessage)
        writeToFile(level: "debug", category: category.name, message: message, metadata: enrichedMetadata)
    }

    static func info(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let enrichedMetadata = enrichMetadata(metadata)
        let formattedMessage = formatMessage(message, metadata: enrichedMetadata)
        os_log(.info, log: category.log, "%{public}@", formattedMessage)
        writeToFile(level: "info", category: category.name, message: message, metadata: enrichedMetadata)
    }

    static func error(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let enrichedMetadata = enrichMetadata(metadata)
        let formattedMessage = formatMessage(message, metadata: enrichedMetadata)
        os_log(.error, log: category.log, "%{public}@", formattedMessage)
        writeToFile(level: "error", category: category.name, message: message, metadata: enrichedMetadata)
    }

    static func fault(_ message: String, category: Category = .general, metadata: LogMetadata? = nil) {
        let enrichedMetadata = enrichMetadata(metadata)
        let formattedMessage = formatMessage(message, metadata: enrichedMetadata)
        os_log(.fault, log: category.log, "%{public}@", formattedMessage)
        writeToFile(level: "fault", category: category.name, message: message, metadata: enrichedMetadata)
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

    private static func writeToFile(level: String, category: String, message: String, metadata: LogMetadata) {
        let entry = LogEntry(
            timestamp: Date(),
            level: level,
            category: category,
            message: message,
            metadata: metadata
        )
        Task {
            await FileLogger.shared.write(entry)
        }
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
