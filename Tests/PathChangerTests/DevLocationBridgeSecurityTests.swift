//
//  DevLocationBridgeSecurityTests.swift
//  PathChangerTests
//
//  Security tests for subprocess execution in DevLocationBridge
//

import XCTest
@testable import PathChanger

final class DevLocationBridgeSecurityTests: XCTestCase {

    // MARK: - Provider Output Connection-Loss Classification (pymobiledevice3 11.4x)

    func testClassifyProviderOutputRecognizesModernUnreachableSignatures() {
        let unreachableOutputs = [
            "OSError: [Errno 65] No route to host",
            "ConnectionRefusedError: [Errno 61] Connect call failed ('fd57:16a4:e2fa::1', 57017, 0, 0)",
            "sock_connect_cb raise OSError Connect call failed",
        ]
        for output in unreachableOutputs {
            guard case .endpointUnreachable? = DevLocationBridge.classifyProviderOutput(output) else {
                return XCTFail("Expected endpointUnreachable for: \(output)")
            }
        }
    }

    func testClassifyProviderOutputTreatsDeadAppTunnelAsEndpointUnreachable() {
        // The helper reports a dead app-owned tunnel with this marker (no hidden
        // fallback tunnel); it must drive the honest connection-lost/uncertain path.
        let output = "TunnelEndpointUnavailable: app tunnel fdc9:1905:6dc0::1:55817 failed (timed out)"
        guard case .endpointUnreachable? = DevLocationBridge.classifyProviderOutput(output) else {
            return XCTFail("Expected endpointUnreachable for: \(output)")
        }
    }

    func testClassifyProviderOutputRecognizesModernDeviceGoneWording() {
        guard case .deviceNotFound? = DevLocationBridge.classifyProviderOutput(
            "Device not found: usbmux has no device matching udid 00000000-0000000000000002"
        ) else {
            return XCTFail("Expected deviceNotFound for usbmux-has-no-device wording")
        }
    }

    func testClassifyProviderOutputPreservesLegacyClassification() {
        guard case .tunneldNotRunning? = DevLocationBridge.classifyProviderOutput("ConnectionError: broken pipe") else {
            return XCTFail("Expected tunneldNotRunning for legacy ConnectionError")
        }
        XCTAssertNil(DevLocationBridge.classifyProviderOutput("location set"))
    }

    // MARK: - Error Type Tests

    // MARK: - Location Injection Error Coverage Tests

    func testAllLocationInjectionErrorsHaveDescriptions() {
        let errors: [LocationInjectionError] = [
            .invalidCoordinates,
            .tunneldNotRunning,
            .deviceNotFound,
            .injectionFailed("test reason"),
            .clearFailed("test reason"),
            .rateLimited,
            .developerModeRequired,
            .endpointUnreachable
        ]

        for error in errors {
            XCTAssertNotNil(error.errorDescription, "Error \(error) should have a description")
            XCTAssertFalse(error.errorDescription!.isEmpty, "Error \(error) description should not be empty")
        }
    }

    func testLocationInjectionErrorRecoverySuggestions() {
        // These errors should have recovery suggestions
        let errorsWithSuggestions: [LocationInjectionError] = [
            .tunneldNotRunning,
            .developerModeRequired,
            .deviceNotFound
        ]

        for error in errorsWithSuggestions {
            XCTAssertNotNil(error.recoverySuggestion, "Error \(error) should have a recovery suggestion")
        }

        // These errors should NOT have recovery suggestions
        let errorsWithoutSuggestions: [LocationInjectionError] = [
            .invalidCoordinates,
            .injectionFailed("test"),
            .clearFailed("test"),
            .rateLimited
        ]

        for error in errorsWithoutSuggestions {
            XCTAssertNil(error.recoverySuggestion, "Error \(error) should not have a recovery suggestion")
        }
    }

    // MARK: - Injection Stats Tests

    func testInjectionStatsInitialization() {
        let stats = InjectionStats()

        XCTAssertEqual(stats.totalInjections, 0)
        XCTAssertEqual(stats.successfulInjections, 0)
        XCTAssertEqual(stats.failedInjections, 0)
        XCTAssertEqual(stats.averageLatencyMs, 0)
        XCTAssertNil(stats.lastInjectionTime)
        XCTAssertEqual(stats.successRate, 0)
    }

    func testInjectionStatsRecordSuccess() {
        var stats = InjectionStats()

        stats.recordSuccess(latencyMs: 100)

        XCTAssertEqual(stats.totalInjections, 1)
        XCTAssertEqual(stats.successfulInjections, 1)
        XCTAssertEqual(stats.failedInjections, 0)
        XCTAssertNotNil(stats.lastInjectionTime)
        XCTAssertEqual(stats.successRate, 100.0)
    }

    func testInjectionStatsRecordFailure() {
        var stats = InjectionStats()

        stats.recordFailure()

        XCTAssertEqual(stats.totalInjections, 1)
        XCTAssertEqual(stats.successfulInjections, 0)
        XCTAssertEqual(stats.failedInjections, 1)
        XCTAssertNotNil(stats.lastInjectionTime)
        XCTAssertEqual(stats.successRate, 0)
    }

    func testInjectionStatsSuccessRate() {
        var stats = InjectionStats()

        // 2 successes, 1 failure = 66.67% success rate
        stats.recordSuccess(latencyMs: 50)
        stats.recordSuccess(latencyMs: 50)
        stats.recordFailure()

        XCTAssertEqual(stats.totalInjections, 3)
        XCTAssertEqual(stats.successfulInjections, 2)
        XCTAssertEqual(stats.failedInjections, 1)
        XCTAssertEqual(stats.successRate, 100.0 * 2.0 / 3.0, accuracy: 0.01)
    }

    func testInjectionStatsRollingAverageLatency() {
        var stats = InjectionStats()

        // First injection sets baseline
        stats.recordSuccess(latencyMs: 100)
        XCTAssertEqual(stats.averageLatencyMs, 10.0, accuracy: 0.01) // alpha=0.1, so 0*0.9 + 100*0.1 = 10

        // Second injection updates rolling average
        stats.recordSuccess(latencyMs: 100)
        // Expected: 10*0.9 + 100*0.1 = 9 + 10 = 19
        XCTAssertEqual(stats.averageLatencyMs, 19.0, accuracy: 0.01)
    }

    // MARK: - Validation Error Tests

    func testValidationErrorDescriptions() {
        let coordError = ValidationError.invalidCoordinates(latitude: 91.0, longitude: 0.0)
        XCTAssertNotNil(coordError.errorDescription)
        XCTAssertTrue(coordError.errorDescription!.contains("91"))

        let udidError = ValidationError.invalidDeviceUDID("invalid")
        XCTAssertNotNil(udidError.errorDescription)
        XCTAssertTrue(udidError.errorDescription!.contains("invalid"))

        let argError = ValidationError.invalidArgument("dangerous;arg")
        XCTAssertNotNil(argError.errorDescription)
        XCTAssertTrue(argError.errorDescription!.contains("dangerous;arg"))

        let pathError = ValidationError.pathTraversalAttempt("../../../etc/passwd")
        XCTAssertNotNil(pathError.errorDescription)
        XCTAssertTrue(pathError.errorDescription!.contains("traversal"))
    }

    func testQueueAndInFlightOwnershipAreBounded() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Device/DevLocationBridge.swift"),
            encoding: .utf8
        )
        let queueSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("PathChanger/Core/RateLimiter.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(queueSource.contains("func queuedRequestIDs()"))
        XCTAssertTrue(source.contains("queuedApplicationContexts = queuedApplicationContexts.filter"))
        XCTAssertTrue(queueSource.contains("func inFlightRequestID(forDeviceID"))
        XCTAssertTrue(queueSource.contains("func waitForInFlightRequest"))
        XCTAssertTrue(queueSource.contains("func finishInFlightRequest"))
        XCTAssertTrue(source.contains("await requestQueue.waitForInFlightRequest"))
        XCTAssertFalse(source.contains("if let queueProcessingTask {\n            await queueProcessingTask.value\n        }"))
    }
}

/// P2-3 (audit #14, R-13): production applies a location only through an acknowledged
/// persistent-helper request. The legacy fire-and-forget surface (AppState and
/// SimulationStateManager `setLocation`, `LocationBridgeManager`, `injectRoute`) and the
/// keep-alive path that counted a still-running subprocess as success are gone.
final class LegacyInjectionSurfaceTests: XCTestCase {
    private struct SourceLine: Equatable, CustomStringConvertible {
        let file: String
        let number: Int
        let text: String
        var description: String { "\(file):\(number): \(text)" }
    }

    /// Every non-comment line of every production Swift file.
    private func productionLines() throws -> [SourceLine] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let production = root.appendingPathComponent("PathChanger")
        let files = FileManager.default.enumerator(at: production, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.path < $1.path } ?? []
        XCTAssertGreaterThan(files.count, 50, "production sources not found under \(production.path)")
        return try files.flatMap { url -> [SourceLine] in
            let name = String(url.path.dropFirst(root.path.count + 1))
            return try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: "\n").enumerated()
                .filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .map { SourceLine(file: name, number: $0.offset + 1, text: $0.element.trimmingCharacters(in: .whitespaces)) }
        }
    }

    func testProductionHasNoLegacyFireAndForgetInjectionSurface() throws {
        let retired = [
            "LocationBridgeManager", "injectRoute(", "keepAlive", "setPerformanceMode",
            "usePersistentBridge", "heldSimulationProcess", "stopHeldSimulation"
        ]
        let hits = try productionLines().filter { line in retired.contains { line.text.contains($0) } }
        XCTAssertEqual(hits, [], "retired legacy injection surface is back in production")
    }

    func testOnlyTheAcknowledgedPersistentPathCallsSetLocation() throws {
        let lines = try productionLines().filter { $0.text.range(of: #"\bsetLocation\("#, options: .regularExpression) != nil }
        let definition = lines.filter { $0.file == "PathChanger/Device/PersistentLocationBridge.swift" && $0.text.hasPrefix("func setLocation(") }
        let deviceCall = lines.filter { $0.file == "PathChanger/Device/DevLocationBridge.swift" && $0.text.contains("PersistentLocationBridge.shared.setLocation(") }
        XCTAssertEqual(definition.count, 1, "the helper's acknowledged setLocation must be the only definition")
        XCTAssertEqual(deviceCall.count, 1, "DevLocationBridge must reach the helper from exactly one place")
        XCTAssertEqual(lines.filter { !definition.contains($0) && !deviceCall.contains($0) }, [],
                       "a production caller or definition outside the acknowledged persistent path")
    }

    func testApplyReachesTheDeviceOnlyThroughTheAcknowledgedPersistentRequest() throws {
        let bridge = try productionLines().filter { $0.file == "PathChanger/Device/DevLocationBridge.swift" }
        XCTAssertEqual(bridge.filter { $0.text.contains(#"subcommand: "set""#) }, [],
                       "a subprocess simulate-location set is a fire-and-forget application")
        let apply = bridge.drop { !$0.text.hasPrefix("func apply(_ request: LocationApplicationRequest)") }
            .prefix { !$0.text.hasPrefix("func clear(target:") }
        XCTAssertFalse(apply.isEmpty, "apply(_:) not found")
        XCTAssertTrue(apply.contains { $0.text.contains("try await applyViaPersistentBridge(") },
                      "apply(_:) must send through the acknowledged persistent request")
    }
}

/// P2-4b (F-26): DevLocationBridge's own one-shot Python subprocess path (`runPython`, its
/// command-structure validator, its output-size constants and the Python-path test hook)
/// had no production caller after P2-3/P2-4, and AppState's "held subprocess exited" loss
/// branch had no producer. They stay gone. The live subprocess paths (DeviceManager,
/// TunneldManager, the bounded runner) and the generic termination handling remain.
final class DeadSubprocessPathTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The non-comment lines of one repository file, trimmed.
    private func productionLines(_ relativePath: String) throws -> [String] {
        try String(contentsOf: Self.root.appendingPathComponent(relativePath), encoding: .utf8)
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
    }

    private func hits(_ patterns: [String], in lines: [String]) -> [String] {
        lines.filter { line in patterns.contains { line.range(of: $0, options: .regularExpression) != nil } }
    }

    private static let retiredTypes = [
        #"\bSubprocessCommandValidator\b"#, #"\bCommandValidationError\b"#, #"\bSubprocessSecurityError\b"#
    ]

    func testDevLocationBridgeRunsNoSubprocessOfItsOwn() throws {
        let bridge = try productionLines("PathChanger/Device/DevLocationBridge.swift")
        let retired = Self.retiredTypes + [
            #"func runPython\("#, #"\brunPythonForTesting\b"#, #"\bBoundedProcessRunner\b"#,
            #"\bmaxOutputSize\b"#, #"\bminOutputSize\b"#, #"\bmaxOutputSizeLimit\b"#,
            #"\bpythonExecutablePath\b"#, #"\bpython3Path\b"#
        ]
        XCTAssertEqual(hits(retired, in: bridge), [], "DevLocationBridge has its own subprocess path again")
        XCTAssertFalse(hits([#"PersistentLocationBridge\.shared\."#], in: bridge).isEmpty,
                       "the managed-helper path is missing")
    }

    func testNoProductionFileUsesTheRetiredValidatorTypes() throws {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: Self.root.appendingPathComponent("PathChanger"), includingPropertiesForKeys: nil
        ))
        var found: [String] = []
        for case let url as URL in enumerator where ["swift", "md"].contains(url.pathExtension) {
            let relative = String(url.path.dropFirst(Self.root.path.count + 1))
            found += try hits(Self.retiredTypes, in: productionLines(relative)).map { "\(relative): \($0)" }
        }
        XCTAssertEqual(found, [], "a retired subprocess validator type is back")
        let deviceManager = try productionLines("PathChanger/Device/DeviceManager.swift")
        XCTAssertFalse(hits([#"func runPython\(arguments"#], in: deviceManager).isEmpty,
                       "the live DeviceManager subprocess path is missing")
        let tunnel = try productionLines("PathChanger/Device/TunneldManager.swift")
        XCTAssertFalse(hits([#"static let maxOutputSize"#], in: tunnel).isEmpty,
                       "the live TunneldManager output limit is missing")
    }

    func testAppStateHasNoHeldSubprocessLossPath() throws {
        let app = try productionLines("PathChanger/PathChangerApp.swift")
        XCTAssertEqual(hits([#"\bheldSubprocessSource\b"#, #"\bheldProcessExited\b"#], in: app), [],
                       "AppState has a held-subprocess loss path again")
        let coordinator = try productionLines("PathChanger/Core/StateManagers/LocationSessionCoordinator.swift")
        XCTAssertEqual(hits([#"\bheldProcessExited\b"#], in: coordinator), [],
                       "the held-subprocess loss event is back")
        XCTAssertFalse(hits([#"bridgeTerminated\(exitCode: exitCode\)"#], in: app).isEmpty,
                       "the generic bridge-termination handling is missing")
    }

    /// P2-4c: nothing produced `LocationInjectionError.timeout` or `.outputSizeExceeded`
    /// once the bridge's own subprocess path was removed (P2-4b); the cases were removed.
    func testLocationInjectionErrorDeclaresNoRetiredCases() throws {
        let bridge = try productionLines("PathChanger/Device/DevLocationBridge.swift")
        XCTAssertEqual(hits([#"^case timeout$"#, #"^case outputSizeExceeded$"#], in: bridge), [],
                       "a retired LocationInjectionError case is back")
        XCTAssertFalse(hits([#"^case endpointUnreachable$"#], in: bridge).isEmpty,
                       "the LocationInjectionError declaration is missing")
    }

    func testNoProductionCodeUsesTheRetiredLocationInjectionErrorCases() throws {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: Self.root.appendingPathComponent("PathChanger"), includingPropertiesForKeys: nil
        ))
        var found: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relative = String(url.path.dropFirst(Self.root.path.count + 1))
            found += try hits([#"\.outputSizeExceeded\b"#, #"LocationInjectionError\.timeout\b"#],
                              in: productionLines(relative)).map { "\(relative): \($0)" }
        }
        XCTAssertEqual(found, [], "a retired LocationInjectionError case is used again")
    }
}

/// P2-5: `FakeLocationInjector.failNextApplication(code:)` throws `FakeError.applicationFailed`,
/// which the coordinator treats as a one-off failure, never a connection loss. A test must not
/// label that failure with text the bridge classifies as a connection loss ("No route to host");
/// a connection loss is modelled with `failNextApplication(with: LocationInjectionError…)`.
final class HonestFailureFixtureTests: XCTestCase {
    private static let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    func testNoRouteToHostIsAConnectionLossForTheBridge() {
        XCTAssertEqual(DevLocationBridge.classifyProviderOutput("No route to host")?.isConnectionLoss, true)
    }

    func testGenericFailureCodesAreNotConnectionLossText() throws {
        let call = try NSRegularExpression(pattern: #"failNextApplication\(code:\s*"([^"]*)"\)"#)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: Self.tests, includingPropertiesForKeys: nil))
        var mislabelled: [String] = []
        var checked = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in call.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let code = String(text[range])
                checked += 1
                if DevLocationBridge.classifyProviderOutput(code)?.isConnectionLoss == true {
                    mislabelled.append("\(url.lastPathComponent): \(code)")
                }
            }
        }
        XCTAssertGreaterThan(checked, 0, "no failNextApplication(code:) call was found; the scan is broken")
        XCTAssertEqual(mislabelled, [], "a generic fake failure is labelled as a connection loss")
    }

    func testTheNamedGenericFailureCodeIsNotConnectionLossText() {
        XCTAssertNotEqual(
            DevLocationBridge.classifyProviderOutput(FakeLocationInjector.genericFailureCode)?.isConnectionLoss, true,
            "FakeLocationInjector.genericFailureCode reads as a connection loss"
        )
    }
}
