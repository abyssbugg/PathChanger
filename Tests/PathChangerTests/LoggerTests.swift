//
//  LoggerTests.swift
//  PathChangerTests
//
//  Tests for Logger and structured logging (CODE-002)
//

import XCTest
@testable import PathChanger

// MARK: - LogMetadata Tests

final class LogMetadataTests: XCTestCase {

    func testEmptyMetadata() {
        let metadata = LogMetadata.empty

        XCTAssertNil(metadata.sessionId)
        XCTAssertNil(metadata.deviceUDID)
        XCTAssertNil(metadata.operationType)
        XCTAssertNil(metadata.additionalInfo)
    }

    func testMetadataWithAllFields() {
        let metadata = LogMetadata(
            sessionId: "test-session-123",
            deviceUDID: "00008030-001234567890ABCD",
            operationType: "setLocation",
            additionalInfo: ["lat": "35.6762", "lon": "139.6503"]
        )

        XCTAssertEqual(metadata.sessionId, "test-session-123")
        XCTAssertEqual(metadata.deviceUDID, "00008030-001234567890ABCD")
        XCTAssertEqual(metadata.operationType, "setLocation")
        XCTAssertNotNil(metadata.additionalInfo)
        XCTAssertEqual(metadata.additionalInfo?["lat"], "35.6762")
    }

    func testMetadataFormattedWithSession() {
        let metadata = LogMetadata(sessionId: "abc123")

        let formatted = metadata.formatted

        XCTAssertTrue(formatted.contains("session=abc123"))
    }

    func testMetadataFormattedWithDevice() {
        let metadata = LogMetadata(deviceUDID: "00008030-001234567890ABCD")

        let formatted = metadata.formatted

        // UDID should be truncated for privacy
        XCTAssertTrue(formatted.contains("device=00008030..."))
        XCTAssertFalse(formatted.contains("001234567890ABCD"))
    }

    func testMetadataFormattedWithOperation() {
        let metadata = LogMetadata(operationType: "clearLocation")

        let formatted = metadata.formatted

        XCTAssertTrue(formatted.contains("op=clearLocation"))
    }

    func testMetadataFormattedWithAdditionalInfo() {
        let metadata = LogMetadata(additionalInfo: ["key1": "value1", "key2": "value2"])

        let formatted = metadata.formatted

        XCTAssertTrue(formatted.contains("key1=value1"))
        XCTAssertTrue(formatted.contains("key2=value2"))
    }

    func testEmptyMetadataFormattedReturnsEmptyString() {
        let metadata = LogMetadata.empty

        XCTAssertEqual(metadata.formatted, "")
    }

    func testMetadataFormattedIsBracketed() {
        let metadata = LogMetadata(sessionId: "test123")

        let formatted = metadata.formatted

        XCTAssertTrue(formatted.hasPrefix("["))
        XCTAssertTrue(formatted.hasSuffix("]"))
    }
}

// MARK: - LogEntry Tests

final class LogEntryTests: XCTestCase {

    func testLogEntryFormattedLine() {
        let entry = LogEntry(
            timestamp: Date(),
            level: "info",
            category: "general",
            message: "Test message",
            metadata: nil
        )

        let line = entry.formattedLine

        XCTAssertTrue(line.contains("[INFO]"))
        XCTAssertTrue(line.contains("[general]"))
        XCTAssertTrue(line.contains("Test message"))
    }

    func testLogEntryWithMetadata() {
        let metadata = LogMetadata(sessionId: "session123", operationType: "test")
        let entry = LogEntry(
            timestamp: Date(),
            level: "debug",
            category: "device",
            message: "Device connected",
            metadata: metadata
        )

        let line = entry.formattedLine

        XCTAssertTrue(line.contains("[DEBUG]"))
        XCTAssertTrue(line.contains("[device]"))
        XCTAssertTrue(line.contains("session=session123"))
        XCTAssertTrue(line.contains("Device connected"))
    }

    func testLogEntryLevelIsUppercased() {
        let entry = LogEntry(
            timestamp: Date(),
            level: "error",
            category: "security",
            message: "Error occurred",
            metadata: nil
        )

        XCTAssertTrue(entry.formattedLine.contains("[ERROR]"))
    }

    func testLogEntryContainsISO8601Timestamp() {
        let entry = LogEntry(
            timestamp: Date(),
            level: "info",
            category: "general",
            message: "Test",
            metadata: nil
        )

        let line = entry.formattedLine

        // ISO8601 format should contain T and Z
        XCTAssertTrue(line.contains("T"))
        XCTAssertTrue(line.contains("Z"))
    }
}

// MARK: - Logger Category Tests

final class LoggerCategoryTests: XCTestCase {

    func testAllCategoriesHaveNames() {
        for category in Logger.Category.allCases {
            XCTAssertFalse(category.name.isEmpty)
            XCTAssertEqual(category.name, category.rawValue)
        }
    }

    func testCategoryCount() {
        // Should have 7 categories: general, session, map, device, security, performance, network
        XCTAssertEqual(Logger.Category.allCases.count, 7)
    }

    func testNetworkCategoryExists() {
        XCTAssertNotNil(Logger.Category.network)
        XCTAssertEqual(Logger.Category.network.name, "network")
    }

    func testPerformanceCategoryExists() {
        XCTAssertNotNil(Logger.Category.performance)
        XCTAssertEqual(Logger.Category.performance.name, "performance")
    }
}

// MARK: - Logger Session Tests

final class LoggerSessionTests: XCTestCase {

    func testSessionIdIsNotEmpty() {
        XCTAssertFalse(Logger.sessionId.isEmpty)
    }

    func testSessionIdCanBeSet() {
        let originalId = Logger.sessionId
        let newId = "test-session-\(UUID().uuidString)"

        Logger.sessionId = newId

        XCTAssertEqual(Logger.sessionId, newId)

        // Restore
        Logger.sessionId = originalId
    }

    func testStartNewSessionChangesSessionId() {
        let originalId = Logger.sessionId

        Logger.startNewSession()

        XCTAssertNotEqual(Logger.sessionId, originalId)
    }

    func testSessionIdAccessIsThreadSafeUnderConcurrentReadsAndWrites() {
        let initial = Logger.sessionId
        let seenLock = NSLock()
        var seen: Set<String> = [initial]
        DispatchQueue.concurrentPerform(iterations: 200) { idx in
            if idx.isMultiple(of: 3) {
                Logger.startNewSession()
            } else {
                let current = Logger.sessionId
                XCTAssertNotNil(UUID(uuidString: current))
                seenLock.lock()
                seen.insert(current)
                seenLock.unlock()
            }
        }
        let finalID = Logger.sessionId
        seen.insert(finalID)
        XCTAssertTrue(seen.count > 1 || finalID != initial, "startNewSession() must visibly rotate Logger.sessionId")
    }
}

// MARK: - Logger File Logging Tests

final class LoggerFileLoggingTests: XCTestCase {

    func testFileLoggingCanBeEnabled() async {
        // Should not throw
        Logger.setFileLoggingEnabled(true)

        // Small delay to allow async operation
        try? await Task.sleep(nanoseconds: 100_000_000)

        let enabled = await Logger.isFileLoggingEnabled()
        XCTAssertTrue(enabled)

        // Disable after test
        Logger.setFileLoggingEnabled(false)
    }

    func testFileLoggingCanBeDisabled() async {
        Logger.setFileLoggingEnabled(true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        Logger.setFileLoggingEnabled(false)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let enabled = await Logger.isFileLoggingEnabled()
        XCTAssertFalse(enabled)
    }

    func testLogDirectoryIsValid() async {
        let logDir = await Logger.getLogDirectory()

        XCTAssertTrue(logDir.path.contains("Logs/PathChanger"))
    }
}

// MARK: - FileLogger Tests

final class FileLoggerTests: XCTestCase {

    func testFileLoggerIsSingleton() async {
        let instance1 = FileLogger.shared
        let instance2 = FileLogger.shared

        // Both should be the same actor instance
        let dir1 = await instance1.getLogDirectory()
        let dir2 = await instance2.getLogDirectory()

        XCTAssertEqual(dir1, dir2)
    }

    func testFileLoggerLogDirectoryPath() async {
        let logDir = await FileLogger.shared.getLogDirectory()

        XCTAssertTrue(logDir.path.contains("Library"))
        XCTAssertTrue(logDir.path.contains("Logs"))
        XCTAssertTrue(logDir.path.contains("PathChanger"))
    }
}

// MARK: - Logger Integration Tests

final class LoggerIntegrationTests: XCTestCase {

    func testLogWithDeviceUDID() {
        // Should not throw - just verifying the API works
        Logger.debug("Test message", category: .device, deviceUDID: "test-udid-123")
        Logger.info("Test message", category: .device, deviceUDID: "test-udid-123")
        Logger.error("Test message", category: .device, deviceUDID: "test-udid-123")
    }

    func testLogWithMetadata() {
        let metadata = LogMetadata(
            sessionId: "test-session",
            deviceUDID: "test-device",
            operationType: "testOp"
        )

        // Should not throw
        Logger.debug("Test debug", metadata: metadata)
        Logger.info("Test info", metadata: metadata)
        Logger.error("Test error", metadata: metadata)
        Logger.fault("Test fault", metadata: metadata)
    }

    func testPerformanceLogging() {
        // Should not throw
        Logger.performance("testOperation", duration: 0.123)
        Logger.performance("anotherOp", duration: 1.5, category: .device)
    }
}

// MARK: - Repeat Suppression Tests

final class LogRepeatSuppressorTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    func testARepeatedFailureAtTheUpdateRateWritesOneLinePerWindow() {
        // Review 2026-11-01: a joystick failure loop wrote error lines at 10 Hz.
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start), ["[Apply] Failed: E"])
        for tick in 1...30 {
            XCTAssertEqual(
                suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start + Double(tick) * 0.1),
                [],
                "tick \(tick)"
            )
        }
        // The window passed: one line with the count of the suppressed repeats.
        XCTAssertEqual(
            suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start + 5.1),
            ["[Apply] Failed: E (repeated 30 times)"]
        )
        XCTAssertEqual(suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start + 5.2), [])
    }

    func testAChangedMessageFlushesTheCountAndPassesAtOnce() {
        var suppressor = LogRepeatSuppressor(window: 5)
        _ = suppressor.lines(for: "A", key: "k", now: start)
        _ = suppressor.lines(for: "A", key: "k", now: start + 0.1)
        _ = suppressor.lines(for: "A", key: "k", now: start + 0.2)
        XCTAssertEqual(
            suppressor.lines(for: "B", key: "k", now: start + 0.3),
            ["A (repeated 2 times)", "B"]
        )
        // Nothing was suppressed for B yet: a change back passes without a summary.
        XCTAssertEqual(suppressor.lines(for: "A", key: "k", now: start + 0.4), ["A"])
    }

    func testTheSameMessageAfterTheWindowWithoutRepeatsHasNoCount() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "A", key: "k", now: start), ["A"])
        XCTAssertEqual(suppressor.lines(for: "A", key: "k", now: start + 6), ["A"])
    }

    func testKeysAreIndependent() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "A", key: "bridge", now: start), ["A"])
        XCTAssertEqual(suppressor.lines(for: "A", key: "app", now: start + 0.1), ["A"])
        XCTAssertEqual(suppressor.lines(for: "A", key: "bridge", now: start + 0.2), [])
    }

    func testEndingAKeyFlushesTheSuppressedCount() {
        // Review 2026-11-01 issue 2: when a failure run stopped, its last count was
        // never written.
        var suppressor = LogRepeatSuppressor(window: 5)
        _ = suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start)
        for tick in 1...7 {
            _ = suppressor.lines(for: "[Apply] Failed: E", key: "apply", now: start + Double(tick) * 0.1)
        }
        XCTAssertEqual(suppressor.end(key: "apply"), ["[Apply] Failed: E (repeated 7 times)"])
        // Ended: a second end has nothing left to write.
        XCTAssertEqual(suppressor.end(key: "apply"), [])
    }

    func testAnIdenticalFailureInsideTheWindowAfterEndIsCountedAndFlushedByTheNextEnd() {
        // Review 2026-11-01-192235 issue 3: end(key:) forgot the entry, so a flapping
        // link (failure, success, failure) wrote every failure line. End keeps the window
        // anchor: the same failure inside the window is counted, not written.
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start), ["E"])
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 0.2), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 0.3), [])
        XCTAssertEqual(suppressor.end(key: "apply"), ["E (repeated 2 times)"])
        // The count was reset; the anchor was not.
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 0.4), [])
        XCTAssertEqual(suppressor.end(key: "apply"), ["E (repeated 1 times)"])
    }

    func testAFailureAfterTheWindowAfterEndPassesAtOnce() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start), ["E"])
        _ = suppressor.lines(for: "E", key: "apply", now: start + 0.1)
        XCTAssertEqual(suppressor.end(key: "apply"), ["E (repeated 1 times)"])
        // Nothing pending and the window passed: the failure is written with no count.
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 5.1), ["E"])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 5.2), [])
    }

    func testAFailureCountedAfterEndIsFlushedByTheFirstIdenticalLineAfterTheWindow() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start), ["E"])
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 1), [])
        XCTAssertEqual(
            suppressor.lines(for: "E", key: "apply", now: start + 5.5),
            ["E (repeated 1 times)"]
        )
        XCTAssertEqual(suppressor.end(key: "apply"), [])
    }

    func testAFailureCountedAfterEndIsFlushedByAChangedMessage() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start), ["E"])
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start + 0.1), [])
        XCTAssertEqual(
            suppressor.lines(for: "F", key: "apply", now: start + 0.2),
            ["E (repeated 1 times)", "F"]
        )
        XCTAssertEqual(suppressor.end(key: "apply"), [])
    }

    func testAFlappingLinkWritesOneFailureLineAndLosesNoCount() {
        // Fail, end, fail, end, fail inside 5 s: one written failure line, and the
        // summaries account for every suppressed failure.
        var suppressor = LogRepeatSuppressor(window: 5)
        var written: [String] = []
        written += suppressor.lines(for: "E", key: "apply", now: start)
        written += suppressor.end(key: "apply")
        written += suppressor.lines(for: "E", key: "apply", now: start + 0.1)
        written += suppressor.end(key: "apply")
        written += suppressor.lines(for: "E", key: "apply", now: start + 0.2)
        written += suppressor.end(key: "apply")
        XCTAssertEqual(written, ["E", "E (repeated 1 times)", "E (repeated 1 times)"])

        // The joystick's 10 Hz: 48 fail/success pairs, all inside one window.
        var flapping = LogRepeatSuppressor(window: 5)
        var lines: [String] = []
        let failures = 48
        for tick in 0..<failures {
            lines += flapping.lines(for: "E", key: "apply", now: start + Double(tick) * 0.1)
            lines += flapping.end(key: "apply")
        }
        XCTAssertEqual(lines.filter { $0 == "E" }.count, 1, "one written failure line")
        let summarized = lines.filter { $0 != "E" }.map(Self.repeatCount)
        XCTAssertFalse(summarized.contains(nil), "every other line is a summary: \(lines)")
        XCTAssertEqual(summarized.compactMap { $0 }.reduce(0, +), failures - 1, "no count lost")
    }

    private static func repeatCount(_ line: String) -> Int? {
        guard line.hasPrefix("E (repeated "), line.hasSuffix(" times)") else { return nil }
        return Int(line.dropFirst("E (repeated ".count).dropLast(" times)".count))
    }

    func testEndWithoutSuppressedLinesWritesNothing() {
        var suppressor = LogRepeatSuppressor(window: 5)
        XCTAssertEqual(suppressor.end(key: "never-seen"), [])
        XCTAssertEqual(suppressor.lines(for: "E", key: "apply", now: start), ["E"])
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        // Ending one key leaves another's count alone.
        _ = suppressor.lines(for: "F", key: "other", now: start)
        _ = suppressor.lines(for: "F", key: "other", now: start + 0.1)
        XCTAssertEqual(suppressor.end(key: "apply"), [])
        XCTAssertEqual(suppressor.end(key: "other"), ["F (repeated 1 times)"])
    }

    func testTheSharedSuppressorEndsAKeyAtTheLevelItsLinesWereWrittenAt() {
        let shared = SharedLogRepeatSuppressor()
        XCTAssertEqual(shared.lines(for: "Q", key: "queued", level: .info), ["Q"])
        XCTAssertEqual(shared.lines(for: "Q", key: "queued", level: .info), [])
        let ended = shared.end(key: "queued")
        XCTAssertEqual(ended.lines, ["Q (repeated 1 times)"])
        XCTAssertEqual(ended.level, .info)

        XCTAssertEqual(shared.lines(for: "F", key: "failed"), ["F"])
        XCTAssertEqual(shared.lines(for: "F", key: "failed"), [])
        XCTAssertEqual(shared.end(key: "failed").level, .error)
        // Nothing pending: no lines and no level.
        let none = shared.end(key: "failed")
        XCTAssertEqual(none.lines, [])
        XCTAssertNil(none.level)

        // Counted after an end (window anchor kept): the summary keeps the level.
        XCTAssertEqual(shared.lines(for: "Q", key: "queued", level: .info), [])
        let again = shared.end(key: "queued")
        XCTAssertEqual(again.lines, ["Q (repeated 1 times)"])
        XCTAssertEqual(again.level, .info)
    }
}

// MARK: - Redaction Tests

final class LogRedactionTests: XCTestCase {
    func testUDIDShapedTokensKeepOnlyTheirFirstEightCharacters() {
        // Review 2026-11-01: provider errors can carry the full device UDID.
        XCTAssertEqual(
            LogRedaction.redactingDeviceIdentifiers("Device 00000000-0000000000000002 not found"),
            "Device 00000000… not found"
        )
        XCTAssertEqual(
            LogRedaction.redactingDeviceIdentifiers(
                "udid=a1b2c3d4e5f60718293a4b5c6d7e8f9012345678, again 00000000-0000000000000002."
            ),
            "udid=a1b2c3d4…, again 00000000…."
        )
    }

    func testOtherIdentifiersAndTextAreUnchanged() {
        let text = "request 251B5D4D-9580-4091-B8E5-026E9344EB3F generation=4 port 49151 deadbeef"
        XCTAssertEqual(LogRedaction.redactingDeviceIdentifiers(text), text)
        XCTAssertEqual(LogRedaction.redactingDeviceIdentifiers(""), "")
    }
}

// MARK: - F-09 Central Redaction Tests

final class LogRedactionPrivacyTests: XCTestCase {

    func testDeviceIdentifiersAreRedacted() {
        // Modern UDID keeps its 8-char prefix (existing LogRedaction contract).
        XCTAssertEqual(
            LogRedaction.redact("device 00000000-0000000000000002 missing"),
            "device 00000000… missing"
        )
        XCTAssertEqual(
            LogRedaction.redact("legacy a1b2c3d4e5f60718293a4b5c6d7e8f9012345678 end"),
            "legacy a1b2c3d4… end"
        )
    }

    func testCoordinatesAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("set latitude: 35.6762 longitude=139.6503 done"),
            "set latitude: [redacted] longitude=[redacted] done"
        )
        XCTAssertEqual(
            LogRedaction.redact("LocationCoordinate(latitude: 1.5, longitude: 2.5)"),
            "LocationCoordinate(latitude: [redacted], longitude: [redacted])"
        )
        XCTAssertEqual(LogRedaction.redact("moved to 35.6762, 139.6503 done"), "moved to [redacted] done")
        XCTAssertEqual(LogRedaction.redact("moved to 35.6762, 139.6503."), "moved to [redacted].")
        XCTAssertEqual(LogRedaction.redact("at -33.8688,151.2093 end"), "at [redacted] end")
        XCTAssertEqual(LogRedaction.redact("at +35.6762, +139.6503 end"), "at [redacted] end")
        XCTAssertEqual(LogRedaction.redact("coords:35.6762,139.6503"), "coords:[redacted]")
        XCTAssertEqual(LogRedaction.redact("bounds 90.00, -180.00 ok"), "bounds [redacted] ok")
        // Out-of-range numbers, versions, timestamps, hyphenated tokens, and unit suffixes survive.
        XCTAssertEqual(LogRedaction.redact("oob 90.01, 139.65 and 35.67, 180.01"), "oob 90.01, 139.65 and 35.67, 180.01")
        XCTAssertEqual(
            LogRedaction.redact("versions 11.49.1, 17.4.1 and ios 17.4, 18.2"),
            "versions 11.49.1, 17.4.1 and ios 17.4, 18.2"
        )
        XCTAssertEqual(
            LogRedaction.redact("ts 2026-12-22 10:20:30.45, 50.60 at 12:34.56, 12.34"),
            "ts 2026-12-22 10:20:30.45, 50.60 at 12:34.56, 12.34"
        )
        XCTAssertEqual(
            LogRedaction.redact("tokens 2026-01-12.34, 56.78 foo-35.67, 139.65 v12.50, 34.25 12.50, 34.25ms versions 12.50, 34.25-rc1"),
            "tokens 2026-01-12.34, 56.78 foo-35.67, 139.65 v12.50, 34.25 12.50, 34.25ms versions 12.50, 34.25-rc1"
        )
    }

    func testIPAddressesAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("rsd at 192.168.1.1 failed"),
            "rsd at [redacted] failed"
        )
        XCTAssertEqual(
            LogRedaction.redact("link-local fe80::1abc gone"),
            "link-local [redacted] gone"
        )
        XCTAssertEqual(
            LogRedaction.redact("v6 2001:db8::ff00:42:8329 x"),
            "v6 [redacted] x"
        )
    }

    func testMACAddressesAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("mac 02:00:00:00:00:ff seen"),
            "mac [redacted] seen"
        )
    }

    func testEmailAddressesAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("contact user@example.com now"),
            "contact [redacted] now"
        )
    }

    func testBearerTokensAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("Authorization: Bearer abcdef1234567890 rejected"),
            "Authorization: Bearer [redacted] rejected"
        )
    }

    func testHomePathsAreRedacted() {
        XCTAssertEqual(
            LogRedaction.redact("wrote /Users/test/Library/Logs/x"),
            "wrote /Users/[redacted]/Library/Logs/x"
        )
    }

    func testBenignLogTextIsUnchanged() {
        let text = "Queue utilization warning: 82% session=abc123 ios=17.4 duration_ms=12.500"
        XCTAssertEqual(LogRedaction.redact(text), text)
    }
}

// MARK: - F-09 FileLogger Hardening Tests

final class FileLoggerHardeningTests: XCTestCase {

    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
    }

    private func makeLogDirectory(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileLoggerHardening-\(label)-\(UUID().uuidString)", isDirectory: true)
        tempDirs.append(dir)
        return dir
    }

    private func logFiles(in dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "log" } ?? []
    }

    private func makeEntry(_ message: String) -> LogEntry {
        LogEntry(timestamp: Date(), level: "info", category: "general", message: message, metadata: nil)
    }

    private func posixPermissions(of url: URL) -> Int? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue
    }

    /// F-09: log directory must be 0700 and log files 0600 regardless of umask.
    func testFileLoggerCreatesOwnerOnlyDirectoryAndFiles() async throws {
        let dir = makeLogDirectory("perms")
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 86_400, now: { Date() })
        await logger.setEnabled(true)
        await logger.write(makeEntry("hello"))

        XCTAssertEqual(posixPermissions(of: dir), 0o700, "log directory must be owner-only")
        let files = logFiles(in: dir)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(posixPermissions(of: files[0]), 0o600, "log file must be owner-only")
    }

    /// F-09: writing while disabled must produce no files at all.
    func testFileLoggerWritesNothingWhenDisabled() async {
        let dir = makeLogDirectory("disabled")
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 86_400, now: { Date() })
        await logger.write(makeEntry("must not appear"))
        XCTAssertTrue(logFiles(in: dir).isEmpty)
    }

    /// F-09: exceeding maxLogSize must rotate to a new file.
    func testFileLoggerRotatesWhenLogExceedsMaxSize() async {
        let dir = makeLogDirectory("size-rotation")
        let logger = FileLogger(logDirectory: dir, maxLogSize: 400, maxLogAge: 86_400, now: { Date() })
        await logger.setEnabled(true)
        let payload = String(repeating: "x", count: 300)
        for _ in 0..<6 {
            await logger.write(makeEntry(payload))
        }
        XCTAssertGreaterThanOrEqual(
            logFiles(in: dir).count, 2,
            "an oversized log must rotate to a new file"
        )
    }

    /// F-09: crossing a calendar day must roll to a new file during writes.
    func testFileLoggerStartsNewFileWhenDayChanges() async {
        let dir = makeLogDirectory("daily-rollover")
        var now = Date()
        // maxLogAge must exceed the clock jump below: file creationDate is real
        // wall-clock time while `now` is injected, so a jump larger than
        // maxLogAge would make the retention sweep delete both files.
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 48 * 60 * 60, now: { now })
        await logger.setEnabled(true)
        await logger.write(makeEntry("day one"))
        // Advance to just after the next calendar-day boundary (always < 48 h).
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
        now = tomorrow.addingTimeInterval(60)
        await logger.write(makeEntry("day two"))
        XCTAssertEqual(
            logFiles(in: dir).count, 2,
            "a new calendar day must roll to a new file"
        )
    }

    /// F-09: age-based retention sweep (regression guard for existing behavior).
    func testFileLoggerPrunesLogsOlderThanMaxAge() async throws {
        let dir = makeLogDirectory("age-prune")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stale = dir.appendingPathComponent("PathChanger-2000-01-01.log")
        FileManager.default.createFile(atPath: stale.path, contents: Data("old".utf8))
        try FileManager.default.setAttributes(
            [.creationDate: Date().addingTimeInterval(-30 * 86_400)],
            ofItemAtPath: stale.path
        )

        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 7 * 86_400, now: { Date() })
        await logger.setEnabled(true) // runs the retention sweep
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stale.path),
            "logs older than maxLogAge must be pruned"
        )
    }

    /// F-09: retention must also bound total retained bytes, evicting oldest first.
    func testFileLoggerBoundsTotalRetainedLogBytes() async throws {
        let dir = makeLogDirectory("byte-budget")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fm = FileManager.default
        // Six 1 KB logs = 6 KB > 5 * 1 KB budget; the oldest must be evicted.
        for index in 0..<6 {
            let file = dir.appendingPathComponent("PathChanger-old-\(index).log")
            fm.createFile(atPath: file.path, contents: Data(repeating: 0x61, count: 1024))
            try fm.setAttributes(
                [.creationDate: Date().addingTimeInterval(-Double(index) * 60)],
                ofItemAtPath: file.path
            )
        }

        let logger = FileLogger(logDirectory: dir, maxLogSize: 1024, maxLogAge: 86_400, now: { Date() })
        await logger.setEnabled(true)

        let survivors = logFiles(in: dir).filter { $0.lastPathComponent.hasPrefix("PathChanger-old-") }
        XCTAssertLessThanOrEqual(
            survivors.count, 5,
            "retention must bound total log bytes (oldest evicted first)"
        )
    }

    /// F-09: export must produce a real zip at a unique temp path per call.
    func testExportLogsProducesUniqueZipArchives() async throws {
        let dir = makeLogDirectory("export")
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 86_400, now: { Date() })
        await logger.setEnabled(true)
        await logger.write(makeEntry("export me"))

        // World-readable regular .log gets tightened to 0600 inside the zip; symlink .log is skipped.
        let looseLog = dir.appendingPathComponent("loose.log")
        FileManager.default.createFile(atPath: looseLog.path, contents: Data("loose".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: looseLog.path)
        let outsideTarget = dir.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: outsideTarget.path, contents: Data("secret".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outsideTarget.path)
        defer { try? FileManager.default.removeItem(at: outsideTarget) }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.log"), withDestinationURL: outsideTarget)

        guard let first = await logger.exportLogs(), let second = await logger.exportLogs() else {
            XCTFail("exportLogs should return archive URLs when logs exist")
            return
        }
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent, "export must use a unique temp path")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        let data = try Data(contentsOf: first)
        XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B], "archive must be a zip (PK signature)")
        XCTAssertEqual(posixPermissions(of: first), 0o600, "exported zip archive must be owner-only (0600)")
        XCTAssertEqual(posixPermissions(of: second), 0o600, "exported zip archive must be owner-only (0600)")
        XCTAssertEqual(posixPermissions(of: first.deletingLastPathComponent()), 0o700, "export directory must be owner-only (0700)")
        XCTAssertEqual(posixPermissions(of: second.deletingLastPathComponent()), 0o700, "export directory must be owner-only (0700)")
        XCTAssertEqual(posixPermissions(of: outsideTarget), 0o644, "symlink target outside log dir must not be chmod'd")

        let unpackDir = makeLogDirectory("unpack")
        let unpack = await BoundedProcessRunner(timeout: 15).run(executable: "/usr/bin/ditto", arguments: ["-x", "-k", first.path, unpackDir.path])
        XCTAssertTrue(unpack.succeeded)
        let unpackedLogs = unpackDir.appendingPathComponent("PathChanger-Logs")
        let unpackedLoose = unpackedLogs.appendingPathComponent("loose.log")
        XCTAssertEqual(posixPermissions(of: unpackedLoose), 0o600)
        XCTAssertEqual(try String(contentsOf: unpackedLoose, encoding: .utf8), "loose")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unpackedLogs.appendingPathComponent("link.log").path))
    }

    /// F-09: export failure must return nil, never crash.
    func testExportLogsReturnsNilWhenLogPathIsNotADirectory() async {
        let dir = makeLogDirectory("export-notdir")
        // A regular file where the log directory should be.
        FileManager.default.createFile(atPath: dir.path, contents: Data("x".utf8))
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 86_400, now: { Date() })
        let url = await logger.exportLogs()
        XCTAssertNil(url, "export failure must return nil, not crash")
    }

    /// F-09: export with no logs returns nil.
    func testExportLogsReturnsNilWithoutLogFiles() async {
        let dir = makeLogDirectory("export-empty")
        let logger = FileLogger(logDirectory: dir, maxLogSize: 1_000_000, maxLogAge: 86_400, now: { Date() })
        let url = await logger.exportLogs()
        XCTAssertNil(url)
    }
}

// MARK: - F-09 Logger Privacy Integration Tests

final class LoggerPrivacyIntegrationTests: XCTestCase {

    /// F-09: the exact string handed to `os_log` must already be redacted —
    /// this is the unified-log-bound payload.
    func testUnifiedLogMessageIsRedacted() {
        let text = Logger.unifiedLogMessage(
            "applied spoof for 00000000-0000000000000002 via 192.0.2.10",
            metadata: LogMetadata(
                deviceUDID: "00008030-001234567890ABCD",
                additionalInfo: ["note": "mail ops@example.com", "latitude": "35.6762", "attempt": "3"]
            )
        )
        XCTAssertFalse(text.contains("00000000-0000000000000002"), "full UDID must not reach os_log")
        XCTAssertFalse(text.contains("192.0.2.10"), "IP must not reach os_log")
        XCTAssertFalse(text.contains("ops@example.com"), "email must not reach os_log")
        XCTAssertFalse(text.contains("35.6762"), "coordinate must not reach os_log")
        XCTAssertTrue(text.contains("device=00008030"), "UDID stays truncated")
        XCTAssertTrue(text.contains("[redacted]"))
    }

    /// F-09: file output passes through the same central redaction.
    func testFileLogOutputIsRedacted() async throws {
        Logger.setFileLoggingEnabled(false)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let dir = await Logger.getLogDirectory()
        Logger.setFileLoggingEnabled(true)
        try? await Task.sleep(nanoseconds: 250_000_000)

        Logger.error("F09PROBE device 00000000-0000000000000002 at 192.0.2.10", category: .device)
        try? await Task.sleep(nanoseconds: 400_000_000)
        Logger.setFileLoggingEnabled(false)

        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "log" } ?? []
        XCTAssertFalse(files.isEmpty, "file logging should have produced a log file")

        let probeLines = files.flatMap { url -> [String] in
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init).filter { $0.contains("F09PROBE") }
        }
        XCTAssertEqual(probeLines.count, 1, "expected exactly one probe line in file logs")
        let line = try XCTUnwrap(probeLines.first)
        XCTAssertTrue(line.contains("[redacted]"), "IP must be redacted in file output: \(line)")
        XCTAssertFalse(line.contains("192.0.2.10"))
        XCTAssertFalse(line.contains("00000000-0000000000000002"))
        XCTAssertTrue(line.contains("00000000…"), "UDID keeps its 8-char prefix")
    }

    /// F-09: Logger must see the file-logging gate synchronously so it can skip
    /// the per-line Task hop when file logging is disabled.
    func testFileLoggingEnabledSnapshotTracksActorState() async {
        Logger.setFileLoggingEnabled(true)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(FileLogger.shared.isEnabledSnapshot)
        Logger.setFileLoggingEnabled(false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(FileLogger.shared.isEnabledSnapshot)
    }

    func testWriteToFileUsesBoundedStreamConsumerInsteadOfPerLineTask() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("PathChanger/Core/Logger.swift"),
            encoding: .utf8
        )
        guard let fnStart = source.range(of: "private static func writeToFile("),
              let fnEnd = source.range(of: "// MARK: - Categories", range: fnStart.upperBound..<source.endIndex) else {
            return XCTFail("Could not locate writeToFile in Logger.swift")
        }
        let body = String(source[fnStart.lowerBound..<fnEnd.lowerBound])
        XCTAssertFalse(body.contains("Task {"), "writeToFile must not spawn an unstructured Task per log line (BL-018)")
        XCTAssertFalse(body.contains("Task.detached"), "writeToFile must not spawn a detached Task per log line (BL-018)")
        XCTAssertTrue(body.contains("fileLogQueue.yield("), "writeToFile must enqueue entries into fileLogQueue")
        XCTAssertTrue(source.contains("AsyncStream<LogEntry>.makeStream"), "File logging must funnel writes through a bounded AsyncStream consumer")
        XCTAssertTrue(source.contains("bufferingPolicy: .bufferingNewest("), "File log stream must use a bounded buffering policy")
    }

    func testFileLoggingPreservesFIFOOrderAcrossRapidBurst() async throws {
        let dir = await Logger.getLogDirectory()
        await FileLogger.shared.setEnabled(true)

        let marker = "BL018FIFO-\(UUID().uuidString)"
        for index in 0..<15 {
            Logger.info("\(marker)-\(String(format: "%02d", index))", category: .general)
        }

        let deadline = Date().addingTimeInterval(3.0)
        var observed: [Int] = []
        while Date() < deadline {
            let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "log" }
                .sorted { $0.path < $1.path }
            let lines = files.flatMap { url -> [String] in
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                return text.split(separator: "\n").map(String.init).filter { $0.contains(marker) }
            }
            observed = lines.compactMap { line -> Int? in
                guard let range = line.range(of: "\(marker)-") else { return nil }
                return Int(line[range.upperBound...].prefix(2))
            }
            if observed.count >= 15 { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        await FileLogger.shared.setEnabled(false)
        XCTAssertEqual(observed, Array(0..<15), "Bounded stream consumer must preserve FIFO log order")
    }
}
