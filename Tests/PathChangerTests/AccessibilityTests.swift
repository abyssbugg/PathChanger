//
//  AccessibilityTests.swift
//  PathChangerTests
//
//  F-26: tests for accessibility behavior that is actually mounted. The identifier,
//  label, hint, focus-manager, keyboard-shortcut and contrast-ratio tables described a
//  UI that does not exist and had zero production call sites; they were removed rather
//  than kept as passing-but-meaningless stubs. What remains tests real types and the
//  VoiceOver announcer's actual delivery.
//

import AppKit
import SwiftUI
import XCTest
@testable import PathChanger

// MARK: - Toast accessibility (real ToastType)

final class ToastAccessibilityTests: XCTestCase {

    func testToastTypesHaveIcons() {
        XCTAssertFalse(ToastType.success.icon.isEmpty)
        XCTAssertFalse(ToastType.error.icon.isEmpty)
        XCTAssertFalse(ToastType.warning.icon.isEmpty)
        XCTAssertFalse(ToastType.info.icon.isEmpty)
    }

    func testToastTypesHaveDistinctColors() {
        XCTAssertNotEqual(String(describing: ToastType.success.color), String(describing: ToastType.error.color))
        XCTAssertNotEqual(String(describing: ToastType.warning.color), String(describing: ToastType.info.color))
    }
}

// MARK: - Onboarding accessibility (real OnboardingStep)

final class OnboardingAccessibilityTests: XCTestCase {

    func testOnboardingStepTitlesAreDescriptive() {
        for step in OnboardingStep.allCases {
            XCTAssertFalse(step.title.isEmpty, "Step \(step) should have a title")
            XCTAssertGreaterThan(step.title.count, 5, "Step title should be descriptive")
        }
    }

    func testOnboardingStepsHaveIcons() {
        for step in OnboardingStep.allCases {
            XCTAssertFalse(step.icon.isEmpty, "Step \(step) should have an icon")
        }
    }
}

// MARK: - Simulation speed accessibility (real SimulationSpeed)

final class SimulationTypeAccessibilityTests: XCTestCase {

    func testSimulationSpeedsHaveDisplayNames() {
        for speed in SimulationSpeed.allCases {
            XCTAssertFalse(speed.displayName.isEmpty, "Speed \(speed) should have display name")
        }
    }

    func testSimulationSpeedsHaveIcons() {
        for speed in SimulationSpeed.allCases {
            XCTAssertFalse(speed.icon.isEmpty, "Speed \(speed) should have icon")
        }
    }
}

// MARK: - Announcer delivery (lane L-ui, F-26)

/// `announce` used to post a notification with no user info, so the message was dropped
/// and VoiceOver heard nothing. The payload — message and priority — must actually be
/// posted, through an injectable seam so tests never touch AppKit.
@MainActor
final class AccessibilityAnnouncerDeliveryTests: XCTestCase {

    private func capturePosts(
        _ announcer: AccessibilityAnnouncer,
        _ body: (AccessibilityAnnouncer) -> Void
    ) -> [(element: Any, userInfo: [NSAccessibility.NotificationUserInfoKey: Any])] {
        var posted: [(Any, [NSAccessibility.NotificationUserInfoKey: Any])] = []
        let previous = announcer.postAnnouncement
        announcer.postAnnouncement = { element, userInfo in posted.append((element, userInfo)) }
        defer { announcer.postAnnouncement = previous }
        body(announcer)
        return posted
    }

    func testAnnouncePostsTheMessageItself() {
        let announcer = AccessibilityAnnouncer.shared
        let posted = capturePosts(announcer) { $0.announce("Route imported") }
        XCTAssertEqual(posted.count, 1, "one announcement per call")
        XCTAssertEqual(posted.first?.userInfo[.announcement] as? String, "Route imported",
                       "the spoken text is the message, not an empty notification")
    }

    func testAnnounceMapsPriorityOntoTheAnnouncementLevel() {
        let announcer = AccessibilityAnnouncer.shared
        let normal = capturePosts(announcer) { $0.announce("Simulation paused") }
        let high = capturePosts(announcer) { $0.announce("Tunnel lost", priority: .high) }
        let normalLevel = normal.first?.userInfo[.priority] as? Int
        let highLevel = high.first?.userInfo[.priority] as? Int
        XCTAssertNotNil(normalLevel)
        XCTAssertNotNil(highLevel)
        XCTAssertGreaterThan(highLevel ?? 0, normalLevel ?? 0,
                             "high priority interrupts; normal waits for the current speech")
    }

    func testConvenienceAnnouncementsCarryTheirText() {
        let announcer = AccessibilityAnnouncer.shared
        let posted = capturePosts(announcer) {
            $0.announceError("Tunnel refused")
            $0.announceLocationSet(latitude: 35.5, longitude: 139.5)
        }
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[0].userInfo[.announcement] as? String, "Error: Tunnel refused")
        XCTAssertFalse((posted[1].userInfo[.announcement] as? String ?? "").isEmpty)
    }
}

// MARK: - UI-006 colour space and WCAG AA contrast (owner decision 2026-12-03, option A)

/// Shared helpers: every DesignSystem colour is checked against its hex value in sRGB,
/// and contrast uses WCAG 2.x relative luminance.
private enum UI006 {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func lines(_ relative: String) throws -> [String] {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            .components(separatedBy: "\n")
    }

    /// Token name -> (light, dark) hex, parsed from DesignSystem.swift.
    static func hexTable() throws -> [String: (light: UInt, dark: UInt)] {
        let text = try lines("PathChanger/UI/DesignSystem.swift").joined(separator: "\n")
        let pattern = #"static let (\w+) = Color\(lightHex: 0x([0-9A-Fa-f]{6}), darkHex: 0x([0-9A-Fa-f]{6})\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        var table: [String: (light: UInt, dark: UInt)] = [:]
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            func group(_ index: Int) -> String { String(text[Range(match.range(at: index), in: text)!]) }
            table[group(1)] = (UInt(group(2), radix: 16)!, UInt(group(3), radix: 16)!)
        }
        return table
    }

    static func rgb(_ hex: UInt) -> [Double] {
        [Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255, 1]
    }

    static func resolved(_ color: NSColor, dark: Bool) -> [Double] {
        var out: [Double] = [0, 0, 0, 1]
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let srgb = color.usingColorSpace(.sRGB)!
            out = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent].map(Double.init)
        }
        return out
    }

    static func luminance(_ color: [Double]) -> Double {
        func channel(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(color[0]) + 0.7152 * channel(color[1]) + 0.0722 * channel(color[2])
    }

    /// `top` (with its alpha) composited over an opaque `base`.
    static func over(_ top: [Double], alpha: Double, _ base: [Double]) -> [Double] {
        (0..<3).map { top[$0] * alpha + base[$0] * (1 - alpha) } + [1]
    }

    static func ratio(_ first: [Double], _ second: [Double]) -> Double {
        let lighter = max(luminance(first), luminance(second)), darker = min(luminance(first), luminance(second))
        return (lighter + 0.05) / (darker + 0.05)
    }

    static let white: [Double] = [1, 1, 1, 1]
    static let black: [Double] = [0, 0, 0, 1]

    static func tokens(in line: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"Organic\.(\w+)"#)
        return regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).map {
            String(line[Range($0.range(at: 1), in: line)!])
        }
    }

    /// TEXT (4.5:1) or ICON (3:1) by the nearest element above the modifier; unknown counts as text.
    static func isIcon(_ lines: [String], at index: Int) -> Bool {
        for candidate in stride(from: index, through: max(0, index - 8), by: -1) {
            let line = lines[candidate]
            if line.contains("Text(") || line.contains("Label(") || line.contains("TextField(") { return false }
            if line.contains("Image(") || line.contains("OrganicGlyphView(") { return true }
        }
        return false
    }
}

final class DesignSystemColourSpaceTests: XCTestCase {
    private let colours: [String: Color] = [
        "bg": Organic.bg, "surface": Organic.surface, "text": Organic.text, "shadow": Organic.shadow,
        "neutral100": Organic.neutral100, "neutral200": Organic.neutral200, "neutral300": Organic.neutral300,
        "neutral400": Organic.neutral400, "neutral500": Organic.neutral500, "neutral600": Organic.neutral600,
        "neutral700": Organic.neutral700, "neutral800": Organic.neutral800, "neutral900": Organic.neutral900,
        "accent": Organic.accent, "accentInk": Organic.accentInk,
        "accent100": Organic.accent100, "accent200": Organic.accent200, "accent300": Organic.accent300,
        "accent400": Organic.accent400, "accent500": Organic.accent500, "accent600": Organic.accent600,
        "accent700": Organic.accent700, "accent800": Organic.accent800, "accent900": Organic.accent900,
        "sage": Organic.sage, "sage100": Organic.sage100, "sage200": Organic.sage200, "sage300": Organic.sage300,
        "sage400": Organic.sage400, "sage500": Organic.sage500, "sage600": Organic.sage600,
        "sage700": Organic.sage700, "sage800": Organic.sage800, "sage900": Organic.sage900,
        "danger": Organic.danger, "actionBlue": Organic.actionBlue,
        "statusGreen": Organic.statusGreen, "statusOrange": Organic.statusOrange, "statusRed": Organic.statusRed,
        "statusBlue": Organic.statusBlue, "statusYellow": Organic.statusYellow
    ]

    func testEveryDesignSystemColourResolvesToItsHexValueInSRGB() throws {
        let table = try UI006.hexTable()
        XCTAssertGreaterThan(table.count, 30, "DesignSystem colour table not found")
        XCTAssertEqual(Set(table.keys).subtracting(colours.keys).sorted(), [],
                       "add new DesignSystem colours to this test's table")
        var mismatched: [String] = []
        for (name, hex) in table.sorted(by: { $0.key < $1.key }) {
            guard let colour = colours[name] else { continue }
            for dark in [false, true] {
                let expected = UI006.rgb(dark ? hex.dark : hex.light)
                let actual = UI006.resolved(NSColor(colour), dark: dark)
                if (0..<3).contains(where: { abs(expected[$0] - actual[$0]) > 0.5 / 255 }) {
                    mismatched.append("\(name) \(dark ? "dark" : "light")")
                }
            }
        }
        XCTAssertEqual(mismatched, [], "DesignSystem colours do not resolve to their sRGB hex value")
    }
}

/// Measured WCAG AA checks for the mounted UI (UI-006). Values come from the DesignSystem hex table,
/// which `DesignSystemColourSpaceTests` proves is what the app draws; system colours are resolved live.
final class DesignSystemContrastTests: XCTestCase {
    private static let organicFiles = [
        "ContentView", "ModeContextCard", "OrganicChrome", "OrganicSettingsSheet", "SavedPlacesCard",
        "OrganicSlider", "JoystickControlView", "JoystickReadout", "StopTravelCardText", "SimulationView",
        "DesignSystem"
    ].map { "PathChanger/UI/\($0).swift" }
    private static let mapOverlayFiles: Set<String> = ["PathChanger/UI/SimulationView.swift", "PathChanger/UI/JoystickControlView.swift"]
    private static let cardSurfaces = ["bg", "surface", "neutral100", "neutral200"]
    private static let inkTokens: Set<String> = Set(
        ["text", "danger"] + (4...9).flatMap { ["neutral\($0)00", "accent\($0)00", "sage\($0)00"] }
    )
    private struct Exemption {
        let file: String, fragment: String, token: String
    }
    /// Inactive controls (WCAG exempts them) and one decorative ring.
    private static let exemptions = [
        Exemption(file: "ContentView.swift", fragment: "enabled ? Organic.accent700 : Organic.neutral600", token: "neutral600"),
        Exemption(file: "ContentView.swift", fragment: "canClear ? Organic.accent700 : Organic.neutral500", token: "neutral500"),
        Exemption(file: "OrganicSettingsSheet.swift", fragment: "isEnabled ? ink : Organic.neutral500", token: "neutral500"),
        Exemption(file: "JoystickControlView.swift", fragment: ".foregroundStyle(Organic.neutral400)", token: "neutral400")
    ]
    /// Large text (22 pt bold) needs 3:1.
    private static let largeText: [(String, String)] = [
        ("ModeContextCard.swift", "progress.isPaused ? Organic.neutral600 : Organic.accent800")
    ]

    private func colour(_ token: String, _ table: [String: (light: UInt, dark: UInt)], dark: Bool) -> [Double]? {
        table[token].map { UI006.rgb(dark ? $0.dark : $0.light) }
    }

    /// The translucent map-overlay fill behind a label: the first `.background(Organic.X.opacity(a))`
    /// within 14 lines, before the next label.
    private static func overlayFill(_ lines: [String], after index: Int) throws -> (token: String, alpha: Double)? {
        let regex = try NSRegularExpression(pattern: #"\.background\(Organic\.(\w+)\.opacity\((0\.\d+)\)\)"#)
        for ahead in lines[(index + 1)..<min(lines.count, index + 15)] {
            if ahead.contains(".foregroundStyle(") { return nil }
            if let match = regex.firstMatch(in: ahead, range: NSRange(ahead.startIndex..., in: ahead)),
               let token = Range(match.range(at: 1), in: ahead), let alpha = Range(match.range(at: 2), in: ahead),
               let value = Double(ahead[alpha]) {
                return (String(ahead[token]), value)
            }
        }
        return nil
    }

    /// Card surfaces, or the overlay fill composited over a white and a black map.
    private func backgrounds(behind overlay: (token: String, alpha: Double)?, _ table: [String: (light: UInt, dark: UInt)],
                             dark: Bool) -> [(String, [Double])] {
        if let overlay, let fill = colour(overlay.token, table, dark: dark) {
            return [("\(overlay.token)@\(overlay.alpha) over light map", UI006.over(fill, alpha: overlay.alpha, UI006.white)),
                    ("\(overlay.token)@\(overlay.alpha) over dark map", UI006.over(fill, alpha: overlay.alpha, UI006.black))]
        }
        return Self.cardSurfaces.compactMap { surface in colour(surface, table, dark: dark).map { (surface, $0) } }
    }

    func testDesignSystemInkMeetsAAOnTheSurfacesItIsDrawnOn() throws {
        let table = try UI006.hexTable()
        var failures: [String] = []
        for file in Self.organicFiles {
            let lines = try UI006.lines(file)
            let name = (file as NSString).lastPathComponent
            for (index, line) in lines.enumerated() where line.contains(".foregroundStyle(") {
                let icon = UI006.isIcon(lines, at: index)
                let large = Self.largeText.contains { $0.0 == name && line.contains($0.1) }
                let threshold = (icon || large) ? 3.0 : 4.5
                let overlay = Self.mapOverlayFiles.contains(file) ? try Self.overlayFill(lines, after: index) : nil
                for token in try UI006.tokens(in: line) where Self.inkTokens.contains(token) {
                    if Self.exemptions.contains(where: { $0.file == name && line.contains($0.fragment) && $0.token == token }) { continue }
                    for dark in [false, true] {
                        guard let ink = colour(token, table, dark: dark) else { continue }
                        for (label, background) in backgrounds(behind: overlay, table, dark: dark) {
                            let ratio = UI006.ratio(ink, background)
                            if ratio < threshold {
                                failures.append(String(format: "%@:%d %@ on %@ (%@) %.2f < %.1f", name, index + 1, token, label, dark ? "dark" : "light", ratio, threshold))
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(failures, [], "DesignSystem ink below WCAG AA:\n" + failures.joined(separator: "\n"))
    }

    func testSegmentedControlLabelsMeetAAOnTheTrack() throws {
        let table = try UI006.hexTable()
        let line = try XCTUnwrap(try UI006.lines("PathChanger/UI/DesignSystem.swift")
            .first { $0.contains("selected ? Organic.accent800 : Organic.") }, "segmented label colour not found")
        var failures: [String] = []
        for token in try UI006.tokens(in: line) {
            for dark in [false, true] {
                guard let ink = colour(token, table, dark: dark), let track = colour("neutral300", table, dark: dark) else { continue }
                let ratio = UI006.ratio(ink, track)
                if ratio < 4.5 { failures.append(String(format: "%@ on neutral300 (%@) %.2f", token, dark ? "dark" : "light", ratio)) }
            }
        }
        XCTAssertEqual(failures, [], "segmented control labels below 4.5:1 on the track")
    }

    private static let systemFiles = ["SettingsView", "OnboardingView", "DiagnosticsView", "DependencyErrorView"]
        .map { "PathChanger/UI/\($0).swift" }

    func testSystemHuesAreNotUsedAsTextOrLowContrastIcons() throws {
        let textHue = try NSRegularExpression(pattern: #"foreground(Color|Style)\(.*\.(blue|green|orange|red|yellow)\b"#)
        let iconHue = try NSRegularExpression(pattern: #"foreground(Color|Style)\(.*\.(green|orange|yellow)\b"#)
        var failures: [String] = []
        for file in Self.systemFiles {
            let lines = try UI006.lines(file)
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                let icon = UI006.isIcon(lines, at: index)
                if (icon ? iconHue : textHue).firstMatch(in: line, range: range) != nil {
                    failures.append("\((file as NSString).lastPathComponent):\(index + 1) \(icon ? "icon" : "text") \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(failures, [], "system hues below AA in Light (text 4.5:1, icons 3:1):\n" + failures.joined(separator: "\n"))
    }

    func testWhiteLabelsSitOnADesignSystemBlueThatMeetsAA() throws {
        let table = try UI006.hexTable()
        var failures: [String] = []
        for file in ["PathChanger/UI/DependencyErrorView.swift", "PathChanger/UI/OnboardingView.swift"] {
            for (index, line) in try UI006.lines(file).enumerated()
            where (line.contains(".background(") || line.contains(".fill(")) && line.contains("Color.blue")
                && !line.contains("Color.blue.opacity(0.1)") && !line.contains("viewModel.currentStep.rawValue ? Color.blue") {
                failures.append("\((file as NSString).lastPathComponent):\(index + 1) system blue fill behind white text")
            }
        }
        for dark in [false, true] {
            guard let blue = colour("actionBlue", table, dark: dark) else { failures.append("Organic.actionBlue missing"); break }
            let ratio = UI006.ratio(UI006.white, blue)
            if ratio < 4.5 { failures.append(String(format: "white on actionBlue (%@) %.2f", dark ? "dark" : "light", ratio)) }
        }
        XCTAssertEqual(failures, [], "white button labels below 4.5:1:\n" + failures.joined(separator: "\n"))
    }

    func testStatusColoursMeetAAOnWindowBackgrounds() throws {
        let table = try UI006.hexTable()
        var failures: [String] = []
        for token in ["statusGreen", "statusOrange", "statusRed", "statusBlue", "statusYellow"] {
            for dark in [false, true] {
                guard let ink = colour(token, table, dark: dark) else { failures.append("Organic.\(token) missing"); break }
                for background in [NSColor.windowBackgroundColor, .controlBackgroundColor, .underPageBackgroundColor] {
                    let ratio = UI006.ratio(ink, UI006.resolved(background, dark: dark))
                    if ratio < 4.5 { failures.append(String(format: "%@ (%@) %.2f", token, dark ? "dark" : "light", ratio)) }
                }
            }
        }
        XCTAssertEqual(failures, [], "status colours below 4.5:1:\n" + failures.joined(separator: "\n"))
    }
}
