//
//  DeviceVersionTests.swift
//  PathChangerTests
//
//  Unit tests for Device iOS version parsing
//

import XCTest
@testable import PathChanger

final class DeviceVersionTests: XCTestCase {

    // MARK: - Major Version Parsing Tests

    func testIOSMajorVersionParsing() {
        // Test iOS 17
        let device17 = Device(
            id: "test-device-001",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.4",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device17.iosMajorVersion, 17)

        // Test iOS 18
        let device18 = Device(
            id: "test-device-002",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.0",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device18.iosMajorVersion, 18)

        // Test iOS 16
        let device16 = Device(
            id: "test-device-003",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone14,5",
            productVersion: "16.5",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device16.iosMajorVersion, 16)
    }

    // MARK: - Minor Version Parsing Tests

    func testIOSMinorVersionParsing() {
        // Test minor version 4
        let device174 = Device(
            id: "test-device-001",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.4",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device174.iosMinorVersion, 4)

        // Test minor version 0
        let device180 = Device(
            id: "test-device-002",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.0",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device180.iosMinorVersion, 0)

        // Test three-part version
        let device1801 = Device(
            id: "test-device-003",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.0.1",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device1801.iosMinorVersion, 0)
    }

    // MARK: - Edge Case Tests

    func testIOSVersionParsingEdgeCases() {
        // Test nil productVersion
        let deviceNilVersion = Device(
            id: "test-device-001",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: nil,
            deviceName: "Test Device"
        )
        XCTAssertNil(deviceNilVersion.iosMajorVersion)
        XCTAssertNil(deviceNilVersion.iosMinorVersion)

        // Test "Unknown" version string
        let deviceUnknown = Device(
            id: "test-device-002",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "Unknown",
            deviceName: "Test Device"
        )
        XCTAssertNil(deviceUnknown.iosMajorVersion)
        XCTAssertNil(deviceUnknown.iosMinorVersion)

        // Test malformed version (single number) - requires major.minor format
        let deviceMalformed = Device(
            id: "test-device-003",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17",
            deviceName: "Test Device"
        )
        // Single-component version should fail to parse (requires major.minor)
        XCTAssertNil(deviceMalformed.iosMajorVersion)
        XCTAssertNil(deviceMalformed.iosMinorVersion)
        // Fail open: malformed version should be treated as supported
        XCTAssertTrue(deviceMalformed.isIOSVersionSupported)

        // Test empty version string
        let deviceEmpty = Device(
            id: "test-device-004",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "",
            deviceName: "Test Device"
        )
        XCTAssertNil(deviceEmpty.iosMajorVersion)
        XCTAssertNil(deviceEmpty.iosMinorVersion)
        // Fail open for empty version
        XCTAssertTrue(deviceEmpty.isIOSVersionSupported)

        // Test version with non-numeric parts
        let deviceNonNumeric = Device(
            id: "test-device-005",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.x",
            deviceName: "Test Device"
        )
        XCTAssertNil(deviceNonNumeric.iosMajorVersion)
        XCTAssertNil(deviceNonNumeric.iosMinorVersion)
        // Fail open for non-numeric version
        XCTAssertTrue(deviceNonNumeric.isIOSVersionSupported)
    }

    // MARK: - Consistency Tests with ArgumentSanitizer

    func testConsistencyWithArgumentSanitizer() {
        // Test that Device and ArgumentSanitizer produce consistent results
        let testVersions = [
            "17.4",
            "17.6",
            "18.0",
            "18.1",
            "16.5",
            "17",       // Single component
            "",         // Empty
            "Unknown",  // Invalid
            "17.x",     // Non-numeric
        ]

        for version in testVersions {
            let device = Device(
                id: "test-device",
                displayName: "Test iPhone",
                connectionType: .usb,
                productType: "iPhone15,2",
                productVersion: version,
                deviceName: "Test Device"
            )

            // Both should produce identical results for isIOSVersionSupported
            let deviceResult = device.isIOSVersionSupported
            let sanitizerResult = ArgumentSanitizer.isIOSVersionSupported(version)

            XCTAssertEqual(
                deviceResult,
                sanitizerResult,
                "Inconsistent results for version '\(version)': Device=\(deviceResult), ArgumentSanitizer=\(sanitizerResult)"
            )
        }
    }

    // MARK: - Version Support Tests

    func testIsIOSVersionSupported() {
        // iOS 17.6 should be supported
        let device176 = Device(
            id: "test-device-001",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.6",
            deviceName: "Test Device"
        )
        XCTAssertTrue(device176.isIOSVersionSupported)

        // iOS 18 / 27 are allowed; they only raise a caution flag
        let device180 = Device(
            id: "test-device-002",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.0",
            deviceName: "Test Device"
        )
        XCTAssertTrue(device180.isIOSVersionSupported)
        XCTAssertTrue(device180.needsModernIOSCaution)

        let device270 = Device(
            id: "test-device-027",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone16,2",
            productVersion: "27.0",
            deviceName: "Test Device"
        )
        XCTAssertTrue(device270.isIOSVersionSupported)
        XCTAssertTrue(device270.needsModernIOSCaution)

        let device181 = Device(
            id: "test-device-003",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone17,1",
            productVersion: "18.1",
            deviceName: "Test Device"
        )
        XCTAssertTrue(device181.isIOSVersionSupported)

        // nil version should be supported (fail open)
        let deviceNilVersion = Device(
            id: "test-device-004",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: nil,
            deviceName: "Test Device"
        )
        XCTAssertTrue(deviceNilVersion.isIOSVersionSupported)

        // iOS 16.5 should be supported
        let device165 = Device(
            id: "test-device-005",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone14,5",
            productVersion: "16.5",
            deviceName: "Test Device"
        )
        XCTAssertTrue(device165.isIOSVersionSupported)
    }

    // MARK: - iosVersion Computed Property Tests

    func testIOSVersionComputedProperty() {
        // Test with valid version
        let device = Device(
            id: "test-device-001",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.4",
            deviceName: "Test Device"
        )
        XCTAssertEqual(device.iosVersion, "17.4")

        // Test with nil version - should return "Unknown"
        let deviceNilVersion = Device(
            id: "test-device-002",
            displayName: "Test iPhone",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: nil,
            deviceName: "Test Device"
        )
        XCTAssertEqual(deviceNilVersion.iosVersion, "Unknown")
    }
}

/// Locked decision 14 (AGENTS.md): iOS 18 and newer, through iOS 27, are allowed with caution
/// UI only; no hard rejection. P2-3b: neither the version helpers nor the live apply path
/// (`DevLocationBridge.apply` through `PersistentLocationBridge.setLocation`) may turn a
/// device's iOS version into a refusal.
final class ApplyNeverBlocksByIOSVersionTests: XCTestCase {
    /// iOS 17 through 27, with patch levels, plus versions nothing can parse.
    private let versions = ["17.0", "17.4", "18.0", "18.4.1", "19.0", "26.1", "27.0", "27.2", "abc", "", "18.x"]

    func testNoIOSVersionIsRejected() {
        for version in versions {
            XCTAssertTrue(IOSVersionHelper.isVersionSupported(version), "IOSVersionHelper rejects \(version.debugDescription)")
            XCTAssertTrue(ArgumentSanitizer.isIOSVersionSupported(version), "ArgumentSanitizer rejects \(version.debugDescription)")
            XCTAssertNoThrow(try ArgumentSanitizer.validateIOSVersion(version), "validateIOSVersion throws for \(version.debugDescription)")
            let device = Device(id: "0000000000000000000000000000000000000018", displayName: "iPhone", connectionType: .usb,
                                productType: "iPhone17,1", productVersion: version, deviceName: "iPhone")
            XCTAssertTrue(device.isIOSVersionSupported, "Device rejects \(version.debugDescription)")
        }
        let unknown = Device(id: "0000000000000000000000000000000000000019", displayName: "iPhone", connectionType: .usb,
                             productType: "iPhone17,1", productVersion: nil, deviceName: "iPhone")
        XCTAssertTrue(unknown.isIOSVersionSupported, "a device with no reported version is rejected")
    }

    /// The bridge never sees a version: `LocationApplicationRequest` carries only the device ID
    /// and transport. These four functions are the whole live apply path, so a version check
    /// added to any of them is a hard block on that path.
    func testTheLiveApplyPathHasNoIOSVersionCheck() throws {
        let path = [
            ("PathChanger/Device/DevLocationBridge.swift", "func apply(_ request: LocationApplicationRequest)"),
            ("PathChanger/Device/DevLocationBridge.swift", "private func applyViaPersistentBridge("),
            ("PathChanger/Device/DevLocationBridge.swift", "private func setLocationViaPersistentBridge("),
            ("PathChanger/Device/PersistentLocationBridge.swift", "func setLocation(")
        ]
        let versionTokens = #"(?i)(productversion|iosversion|osversion|isversionsupported|parseversion|iosmajorversion|iosminorversion|needsmodernioscaution)"#
        for (file, signature) in path {
            let body = try functionBody(file: file, signature: signature)
            XCTAssertGreaterThan(body.count, 5, "\(file): \(signature) not found or empty")
            let hits = body.filter { $0.range(of: versionTokens, options: .regularExpression) != nil }
            XCTAssertEqual(hits, [], "\(file): \(signature) checks the iOS version")
        }
    }

    /// No production code constructs `unsupportedIOSVersion`: the case is only declared and
    /// matched, never thrown.
    func testNoProductionCodeThrowsUnsupportedIOSVersion() throws {
        let root = Self.repositoryRoot.appendingPathComponent("PathChanger")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 50, "production sources not found under \(root.path)")
        var hits: [String] = []
        for url in files {
            for (index, line) in try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                let text = line.trimmingCharacters(in: .whitespaces)
                guard !text.hasPrefix("//"), text.contains("unsupportedIOSVersion("),
                      !text.hasPrefix("case unsupportedIOSVersion("), !text.hasPrefix("case .unsupportedIOSVersion(") else { continue }
                hits.append("\(url.lastPathComponent):\(index + 1): \(text)")
            }
        }
        XCTAssertEqual(hits, [], "production code raises unsupportedIOSVersion")
    }

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The lines of the function whose declaration starts with `signature`, through its
    /// closing brace (braces counted per line; the bodies checked hold no brace in a string).
    private func functionBody(file: String, signature: String) throws -> [String] {
        let lines = try String(contentsOf: Self.repositoryRoot.appendingPathComponent(file), encoding: .utf8)
            .components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(signature) }) else { return [] }
        var depth = 0, opened = false, body: [String] = []
        for line in lines[start...] {
            body.append(line)
            depth += line.filter { $0 == "{" }.count - line.filter { $0 == "}" }.count
            opened = opened || line.contains("{")
            if opened && depth <= 0 { break }
        }
        return body
    }
}

/// UI-007: the iPhone label named the iOS version three times ("Sam's iPhone (iOS 27.2) (iOS 27.2) · iOS 27.2").
/// `lockdown info` prints JSON (`print_json`: `json.dumps(sort_keys=True, indent=4)`), which the old
/// `key: value` parser never read, so the enriched name fell back to the already-decorated row name and the
/// version was appended again; Settings then appended it a third time.
final class DeviceLabelNamesTheVersionOnceTests: XCTestCase {
    /// Byte-for-byte the shape `pymobiledevice3 lockdown info` prints when stdout is not a terminal.
    private let lockdownInfoJSON = """
        {
            "ActivationState": "Activated",
            "BuildVersion": "24C5",
            "DeviceClass": "iPhone",
            "DeviceName": "Sam's iPhone",
            "PasswordProtected": false,
            "ProductType": "iPhone16,1",
            "ProductVersion": "27.2",
            "SupportedDeviceFamilies": [
                1
            ],
            "UniqueDeviceID": "00008130-TEST"
        }
        """

    private let listed = Device(
        id: "00008130-TEST", displayName: "Sam's iPhone (iOS 27.1)", connectionType: .usb,
        productType: nil, productVersion: "27.1", deviceName: "Sam's iPhone"
    )

    private func versionMentions(_ text: String) -> Int {
        text.components(separatedBy: "iOS ").count - 1
    }

    func testLockdownInfoJSONSuppliesTheNameModelAndVersion() {
        let device = Device.enrichedFromLockdownInfo(udid: listed.id, output: lockdownInfoJSON, base: listed)
        XCTAssertEqual(device.displayName, "Sam's iPhone (iOS 27.2)")
        XCTAssertEqual(device.deviceName, "Sam's iPhone")
        XCTAssertEqual(device.productVersion, "27.2")
        XCTAssertEqual(device.productType, "iPhone16,1")
    }

    func testEnrichmentWithoutALockdownNameNamesTheVersionOnce() {
        for output in ["{}", "", "not json"] {
            let device = Device.enrichedFromLockdownInfo(udid: listed.id, output: output, base: listed)
            XCTAssertEqual(device.displayName, "Sam's iPhone (iOS 27.1)", "output: \(output)")
            XCTAssertEqual(device.deviceName, "Sam's iPhone", "output: \(output)")
        }
    }

    func testEnrichingAnEnrichedRowAgainNamesTheVersionOnce() {
        var device = listed
        for _ in 0..<3 {
            device = Device.enrichedFromLockdownInfo(udid: device.id, output: "{}", base: device)
        }
        XCTAssertEqual(versionMentions(device.displayName), 1, device.displayName)
    }

    func testSettingsRowNamesTheVersionOnce() {
        let device = Device.enrichedFromLockdownInfo(udid: listed.id, output: lockdownInfoJSON, base: listed)
        XCTAssertEqual(OrganicDeviceChromeText.settingsSummary(device), "Sam's iPhone · iOS 27.2")
        XCTAssertEqual(OrganicDeviceChromeText.settingsSummary(nil), "None selected")
    }

    func testDiagnosticsNamesThePhoneWithoutTheVersion() {
        // Diagnostics appends " (iOS <version>)" itself (SystemDiagnostics.checkSelectedDevice).
        let selected = DiagnosticsSnapshot.SelectedDevice(device: listed, transport: .wifi)
        XCTAssertEqual(selected.displayName, "Sam's iPhone")
        XCTAssertEqual(selected.productVersion, "27.1")
    }
}
