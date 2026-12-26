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

    /// CI-TESTS: the system backgrounds the status colours sit on, as macOS 27.3 resolves them in Aqua and
    /// Dark Aqua (sRGB, measured 2026-12-05). The contrast check uses these fixed values so it does not depend
    /// on the host's macOS; `testTheReferenceBackgroundsMatchTheSystem` keeps them in step with the running
    /// system. `underPageBackgroundColor` is not a reference (CI-TESTS-2): the app never draws on it, and the
    /// CircleCI image resolves it in Aqua as #969696, which caused the first CI contrast failure.
    struct ReferenceBackground {
        let name: String, color: NSColor, light: UInt, dark: UInt
    }

    static let referenceBackgrounds = [
        ReferenceBackground(name: "windowBackgroundColor", color: .windowBackgroundColor, light: 0xFFFFFF, dark: 0x1E1E1E),
        ReferenceBackground(name: "controlBackgroundColor", color: .controlBackgroundColor, light: 0xFFFFFF, dark: 0x1E1E1E)
    ]

    /// Whether this host resolves a dynamic colour for the requested drawing appearance.
    static var hostResolvesDrawingAppearances: Bool {
        luminance(resolved(.windowBackgroundColor, dark: false)) > luminance(resolved(.windowBackgroundColor, dark: true)) + 0.3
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
    static let organicFiles = [
        "ContentView", "ModeContextCard", "OrganicChrome", "OrganicSettingsSheet", "SavedPlacesCard",
        "OrganicSlider", "JoystickControlView", "JoystickReadout", "StopTravelCardText", "SimulationView",
        "MapLookAroundAndModes", "DesignSystem", "SettingsPanelSections"
    ].map { "PathChanger/UI/\($0).swift" }
    private static let mapOverlayFiles: Set<String> = [
        "PathChanger/UI/SimulationView.swift",
        "PathChanger/UI/JoystickControlView.swift",
        "PathChanger/UI/MapLookAroundAndModes.swift"
    ]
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

    /// Files drawn on system backgrounds; ErrorDialogView (ContentView error sheet) and ToastView
    /// (`.withToasts()` in ContentView) are mounted too (UI-006b).
    static let systemFiles = ["OnboardingView", "DiagnosticsView", "DependencyErrorView",
                              "ErrorDialogView", "ToastView"]
        .map { "PathChanger/UI/\($0).swift" }

    func testSystemHuesAreNotUsedAsTextOrLowContrastIcons() throws {
        let textHue = try NSRegularExpression(pattern: #"foreground(Color|Style)\(.*\.(blue|green|orange|red|yellow)\b"#)
        let iconHue = try NSRegularExpression(pattern: #"foreground(Color|Style)\(.*\.(green|orange|yellow)\b"#)
        // A colour accessor (`var color: Color { switch … return .orange }`) feeds text or icons elsewhere.
        let accessorHue = try NSRegularExpression(pattern: #"return \.(blue|green|orange|red|yellow)\b"#)
        var failures: [String] = []
        for file in Self.systemFiles {
            let lines = try UI006.lines(file)
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if accessorHue.firstMatch(in: line, range: range) != nil {
                    failures.append("\((file as NSString).lastPathComponent):\(index + 1) accessor \(line.trimmingCharacters(in: .whitespaces))")
                    continue
                }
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
                for background in UI006.referenceBackgrounds {
                    let ratio = UI006.ratio(ink, UI006.rgb(dark ? background.dark : background.light))
                    if ratio < 4.5 { failures.append(String(format: "%@ (%@) %.2f", token, dark ? "dark" : "light", ratio)) }
                }
            }
        }
        XCTAssertEqual(failures, [], "status colours below 4.5:1:\n" + failures.joined(separator: "\n"))
    }

    /// CI-TESTS: the fixed backgrounds above match what this macOS draws, where the host honours an appearance.
    func testTheReferenceBackgroundsMatchTheSystem() throws {
        let light = UI006.resolved(.windowBackgroundColor, dark: false), dark = UI006.resolved(.windowBackgroundColor, dark: true)
        try XCTSkipUnless(UI006.hostResolvesDrawingAppearances,
                          "This host does not resolve a drawing appearance: window background Aqua \(light), Dark Aqua \(dark)")
        for background in UI006.referenceBackgrounds {
            for isDark in [false, true] {
                let expected = UI006.rgb(isDark ? background.dark : background.light)
                let actual = UI006.resolved(background.color, dark: isDark)
                for channel in 0..<3 {
                    XCTAssertEqual(actual[channel], expected[channel], accuracy: 0.01,
                                   "\(background.name) \(isDark ? "dark" : "light") channel \(channel)")
                }
            }
        }
    }
}

/// UI-006b: every view file in PathChanger/UI is in a contrast scan, provably colour-free, or provably
/// unmounted (none of its types or modifiers is referenced outside its own file).
final class MountedViewCoverageTests: XCTestCase {
    /// File -> why it is believed unmounted. Each entry is re-proved below; F-26 deleted the old six.
    static let unmounted: [String: String] = [:]
    static let colourFree = ["Accessibility", "WindowChrome"]

    private func uiFiles() throws -> [String] {
        let folder = UI006.root.appendingPathComponent("PathChanger/UI")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".swift") }.map { ($0 as NSString).deletingPathExtension }.sorted()
    }

    /// Every Swift source under PathChanger/ except `file` itself, joined.
    private func otherSources(than file: String) throws -> String {
        let folder = UI006.root.appendingPathComponent("PathChanger")
        let paths = FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []
        return try paths.filter { $0.hasSuffix(".swift") && $0 != "UI/\(file).swift" }
            .map { try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
    }

    /// What another file could mount: the file's type names and its `extension View` modifiers.
    private func mountableNames(_ text: String) throws -> Set<String> {
        let type = try NSRegularExpression(pattern: #"^\s*(?:[a-z]+ )*(?:struct|class|enum) (\w+)"#)
        let function = try NSRegularExpression(pattern: #"func (\w+)\("#)
        var names: Set<String> = [], inViewExtension = false
        for line in text.components(separatedBy: "\n") {
            let range = NSRange(line.startIndex..., in: line)
            if line.hasPrefix("extension View") { inViewExtension = true } else if line == "}" { inViewExtension = false }
            if let match = type.firstMatch(in: line, range: range) {
                names.insert(String(line[Range(match.range(at: 1), in: line)!]))
            } else if inViewExtension, let match = function.firstMatch(in: line, range: range) {
                names.insert(String(line[Range(match.range(at: 1), in: line)!]))
            }
        }
        return names
    }

    func testEveryUIFileIsScannedColourFreeOrProvablyUnmounted() throws {
        let scanned = Set((DesignSystemContrastTests.organicFiles + DesignSystemContrastTests.systemFiles)
            .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension })
        let colour = try NSRegularExpression(pattern: #"Color|foreground|\.fill\(|\.background\("#)
        var failures: [String] = []
        for file in try uiFiles() {
            let text = try UI006.lines("PathChanger/UI/\(file).swift").joined(separator: "\n")
            let range = NSRange(text.startIndex..., in: text)
            if Self.colourFree.contains(file) {
                if colour.firstMatch(in: text, range: range) != nil { failures.append("\(file): listed colour-free but sets colours") }
                continue
            }
            if let reason = Self.unmounted[file] {
                let others = try otherSources(than: file)
                for name in try mountableNames(text) where others.range(
                    of: #"(?<!enum |struct |class |extension |func )\b\#(name)\b"#, options: .regularExpression) != nil {
                    failures.append("\(file): listed unmounted (\(reason)) but \(name) is used outside it")
                }
                continue
            }
            if !scanned.contains(file) { failures.append("\(file): not in a contrast scan") }
        }
        XCTAssertEqual(failures, [], "UI files outside the contrast scans:\n" + failures.joined(separator: "\n"))
    }
}

/// UI-006b: each pair UI-006/UI-006b changed keeps AA in Dark and is not darker-contrast than the parent
/// drew it (parent DesignSystem colours were built with `calibratedRed:`; system colours resolve live).
final class DarkNonRegressionTests: XCTestCase {
    enum Ink {
        case token(String), system(NSColor), white
    }
    enum Ground {
        case token(String), system(NSColor), tint(Ink, alpha: Double, over: [Ground]), map(token: String, alpha: Double)
    }
    struct Pair {
        let name: String, before: Ink, after: Ink, grounds: [Ground], minimum: Double
        /// Where the fix changed the fill rather than the ink (white labels on actionBlue).
        var afterGrounds: [Ground]?
    }
    /// Pair name -> owner-visible reason a Dark ratio may drop (ledger-recorded). None today.
    static let acceptedDarkDrops: [String: String] = [:]

    private static let card: [Ground] = ["bg", "surface", "neutral100", "neutral200"].map { .token($0) }
    private static let window: [Ground] = [.system(.windowBackgroundColor), .system(.controlBackgroundColor),
                                           .system(.underPageBackgroundColor)]
    static let pairs: [Pair] = [
        Pair(name: "secondary text", before: .token("neutral600"), after: .token("neutral700"), grounds: card, minimum: 4.5),
        Pair(name: "status text", before: .token("sage600"), after: .token("sage700"), grounds: card, minimum: 4.5),
        Pair(name: "icons", before: .token("neutral500"), after: .token("neutral600"), grounds: card, minimum: 3),
        Pair(name: "coach mark", before: .token("accent400"), after: .token("accent700"), grounds: [.token("neutral100")], minimum: 4.5),
        Pair(name: "segmented label", before: .token("neutral700"), after: .token("neutral800"), grounds: [.token("neutral300")], minimum: 4.5),
        Pair(name: "map overlay label", before: .token("neutral700"), after: .token("neutral800"),
             grounds: [.map(token: "neutral100", alpha: 0.75)], minimum: 4.5),
        Pair(name: "green", before: .system(.systemGreen), after: .token("statusGreen"), grounds: window, minimum: 4.5),
        Pair(name: "orange", before: .system(.systemOrange), after: .token("statusOrange"), grounds: window, minimum: 4.5),
        Pair(name: "red", before: .system(.systemRed), after: .token("statusRed"), grounds: window, minimum: 4.5),
        Pair(name: "blue", before: .system(.systemBlue), after: .token("statusBlue"), grounds: window, minimum: 4.5),
        Pair(name: "yellow", before: .system(.systemYellow), after: .token("statusYellow"), grounds: window, minimum: 4.5),
        Pair(name: "orange on orange callout", before: .system(.systemOrange), after: .token("statusOrange"),
             grounds: [.tint(.system(.systemOrange), alpha: 0.1, over: window)], minimum: 4.5),
        Pair(name: "white on blue fill", before: .white, after: .white,
             grounds: [.system(.systemBlue)], minimum: 4.5, afterGrounds: [.token("actionBlue")]),
        Pair(name: "white on 70% blue fill", before: .white, after: .white,
             grounds: [.tint(.system(.systemBlue), alpha: 0.7, over: window)], minimum: 4.5,
             afterGrounds: [.token("actionBlue")])
    ]

    private func ink(_ ink: Ink, _ table: [String: (light: UInt, dark: UInt)], dark: Bool, parent: Bool) -> [Double] {
        switch ink {
        case .white: return UI006.white
        case .system(let color): return UI006.resolved(color, dark: dark)
        case .token(let name):
            guard let hex = table[name].map({ dark ? $0.dark : $0.light }) else { return UI006.black }
            guard parent else { return UI006.rgb(hex) }
            let rgb = UI006.rgb(hex)
            let calibrated = NSColor(calibratedRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1).usingColorSpace(.sRGB)!
            return [calibrated.redComponent, calibrated.greenComponent, calibrated.blueComponent, 1].map(Double.init)
        }
    }

    private func grounds(_ ground: Ground, _ table: [String: (light: UInt, dark: UInt)], dark: Bool,
                         parent: Bool) -> [(String, [Double])] {
        switch ground {
        case .token(let name): return [(name, ink(.token(name), table, dark: dark, parent: parent))]
        case .system(let color): return [(color.description.components(separatedBy: " ").last ?? "system",
                                          UI006.resolved(color, dark: dark))]
        case .tint(let fill, let alpha, let over):
            let top = ink(fill, table, dark: dark, parent: parent)
            return over.flatMap { grounds($0, table, dark: dark, parent: parent) }
                .map { ("tint@\(alpha) over \($0.0)", UI006.over(top, alpha: alpha, $0.1)) }
        case .map(let token, let alpha):
            let top = ink(.token(token), table, dark: dark, parent: parent)
            return [("\(token)@\(alpha) over light map", UI006.over(top, alpha: alpha, UI006.white)),
                    ("\(token)@\(alpha) over dark map", UI006.over(top, alpha: alpha, UI006.black))]
        }
    }

    func testEveryFixedPairKeepsAAInDarkAndDoesNotDropBelowTheParent() throws {
        let table = try UI006.hexTable()
        var failures: [String] = [], rows = ["appearance|pair|ground|parent|fix"]
        for pair in Self.pairs {
            for dark in [false, true] {
                for (index, ground) in pair.grounds.enumerated() {
                    let before = grounds(ground, table, dark: dark, parent: true)
                    let after = grounds(pair.afterGrounds?[index] ?? ground, table, dark: dark, parent: false)
                    for (slot, (label, groundBefore)) in before.enumerated() {
                        let old = UI006.ratio(ink(pair.before, table, dark: dark, parent: true), groundBefore)
                        let new = UI006.ratio(ink(pair.after, table, dark: dark, parent: false), after[min(slot, after.count - 1)].1)
                        rows.append(String(format: "%@|%@|%@#%d|%.2f|%.2f", dark ? "dark" : "light",
                                           pair.name, label, index, old, new))
                        guard dark else { continue }
                        if new < pair.minimum { failures.append(String(format: "%@ on %@: %.2f < %.1f", pair.name, label, new, pair.minimum)) }
                        if new < old - 0.005 && Self.acceptedDarkDrops[pair.name] == nil {
                            failures.append(String(format: "%@ on %@: dark %.2f -> %.2f", pair.name, label, old, new))
                        }
                    }
                }
            }
        }
        // The before/after table for the ledger (UI-006b).
        let tablePath = FileManager.default.temporaryDirectory.appendingPathComponent("pathchanger-ui006-pairs.txt")
        try rows.joined(separator: "\n").write(to: tablePath, atomically: true, encoding: .utf8)
        XCTAssertEqual(failures, [], "fixed pairs below AA or below the parent in Dark:\n" + failures.joined(separator: "\n"))
    }
}
