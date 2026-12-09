import AppKit
import MapKit
import SwiftUI
import XCTest
@testable import PathChanger

final class MapZoomTests: XCTestCase {
    func testScaledZoomsInRelativeToCurrentSpan() {
        let start = MKCoordinateSpan(latitudeDelta: 0.06, longitudeDelta: 0.06)
        let once = MapZoom.scaled(start, factor: 0.8)
        let twice = MapZoom.scaled(once, factor: 0.8)
        XCTAssertEqual(once.latitudeDelta, 0.048, accuracy: 0.0001)
        XCTAssertLessThan(twice.latitudeDelta, once.latitudeDelta)
        XCTAssertNotEqual(twice.latitudeDelta, once.latitudeDelta, accuracy: 0.00001)
    }

    func testScaledZoomsOutManyTimesUntilClamp() {
        var span = MKCoordinateSpan(latitudeDelta: 0.06, longitudeDelta: 0.06)
        var previous = span.latitudeDelta
        var steps = 0
        while steps < 20 {
            span = MapZoom.scaled(span, factor: 1.25)
            if span.latitudeDelta >= MapZoom.maxDelta - 0.0001 { break }
            XCTAssertGreaterThan(span.latitudeDelta, previous)
            previous = span.latitudeDelta
            steps += 1
        }
        XCTAssertGreaterThan(steps, 3)
        let clamped = MapZoom.scaled(MKCoordinateSpan(latitudeDelta: 80, longitudeDelta: 80), factor: 1.25)
        XCTAssertEqual(clamped.latitudeDelta, MapZoom.maxDelta, accuracy: 0.0001)
    }

    func testScaledDoesNotRequireAPinnedLocation() {
        let start = MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        let next = MapZoom.scaled(start, factor: 0.8)
        XCTAssertEqual(next.latitudeDelta, 0.016, accuracy: 0.0001)
    }
}

// MARK: - Q7: the window grid (minimum, one-row threshold, large x five modes x Light/Dark)

/// What one grid window recorded after its final layout pass (`MapOverlayFrames.settled`).
struct GridMeasurement {
    let frames: [String: CGRect]
    /// The text of every caption the window draws (`CardCaption.frameKeyPrefix`).
    var captions: [String] {
        frames.keys.filter { $0.hasPrefix(CardCaption.frameKeyPrefix) }
            .map { String($0.dropFirst(CardCaption.frameKeyPrefix.count)) }.sorted()
    }
}

/// Q7 (master queue v2): every mode's window at the minimum (800 x 560, WIN-2), the one-row design
/// window (1180 x 760) and a large window (1800 x 1100), in Light and Dark. Each window keeps its size,
/// the mode card and its Move footer sit inside the window, the card covers none of the title bar, the
/// mode buttons, the zoom buttons or the coordinate footer, Light and Dark lay out the same, and the card
/// draws no caption (UX-1 / D-UX1) except the two run warnings while a route runs. The accessibility
/// audit stays at source level (`UIAccessibilityLabelTests`): the test host exposes no SwiftUI
/// accessibility tree, so live VoiceOver stays on the owner's checklist.
@MainActor
extension GUIArrangementSnapshotTests {
    static let gridSizes = [WindowLayout.minimumContentSize, WindowLayout.oneRowDesignSize, CGSize(width: 1800, height: 1100)]
    private static let gridKeys = ["titleBar", "modeGroup", "zoomStack", "mapFooterContent"]
    private static let sameInBothThemes = ["modeCard", "cardFooter", "modeGroup", "zoomStack"]

    func measureGrid(_ state: AppState, _ initial: ContentViewInitialState, size: CGSize, dark: Bool, name: String) async -> GridMeasurement {
        // An earlier window's views keep laying out and would overwrite the shared records: take them down first.
        closeWindows()
        MapOverlayFrames.frames = [:]
        MapOverlayFrames.settled = [:]
        MapOverlayFrames.locationRow = nil
        let container = await render(window(state, initial), size: size, dark: dark, name: "grid-\(name)", titled: true)
        for _ in 0..<10 {
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            await Task.yield()
        }
        return GridMeasurement(frames: MapOverlayFrames.settled)
    }

    private func inside(_ frame: CGRect, _ bounds: CGRect) -> Bool {
        frame.minX >= bounds.minX - 0.5 && frame.maxX <= bounds.maxX + 0.5
            && frame.minY >= bounds.minY - 0.5 && frame.maxY <= bounds.maxY + 0.5
    }

    func gridProblems(_ measured: GridMeasurement, size: CGSize, name: String, captions expected: [String]) -> [String] {
        let bounds = CGRect(origin: .zero, size: size)
        guard let card = measured.frames["modeCard"] else { return ["\(name): the mode card was not measured"] }
        var problems: [String] = []
        if !inside(card, bounds) { problems.append("\(name): the mode card \(card) is cut by the window \(bounds)") }
        if let footer = measured.frames["cardFooter"] {
            if !inside(footer, card) || !inside(footer, bounds) {
                problems.append("\(name): the card footer \(footer) is cut (card \(card))")
            }
        } else {
            problems.append("\(name): the card footer was not measured")
        }
        for key in Self.gridKeys {
            guard let frame = measured.frames[key] else { problems.append("\(name): \(key) was not measured"); continue }
            if !inside(frame, bounds) { problems.append("\(name): \(key) \(frame) is cut by the window \(bounds)") }
            let shared = frame.intersection(card)
            if !shared.isNull, shared.width > 0.5, shared.height > 0.5 {
                problems.append("\(name): the mode card \(card) covers \(key) \(frame)")
            }
        }
        if measured.captions != expected.sorted() {
            problems.append("\(name): the card draws the captions \(measured.captions), expected \(expected.sorted())")
        }
        return problems
    }

    private func gridState(_ mode: AppMode) async -> AppState {
        switch mode {
        case .teleport:
            let state = makeState(mode: .teleport)
            await hold(stops[0], on: state, thenMode: .teleport)
            state.stageLocation(stops[2], for: .teleport)
            return state
        case .joystick:
            let state = makeState(mode: .joystick)
            await hold(stops[0], on: state, thenMode: .joystick)
            return state
        case .twospot:
            return makeState(mode: .twospot, stops: [stops[0], far])
        default:
            return makeState(mode: mode, stops: stops)
        }
    }

    /// Measures `state` at every grid size in Light and Dark and returns what is wrong.
    private func gridRun(_ state: AppState, mode: AppMode, captions: [String], tag: String) async -> [String] {
        var problems: [String] = []
        for size in Self.gridSizes {
            var light: GridMeasurement?
            for dark in [false, true] {
                let name = "\(tag)-\(label(size))-\(dark ? "dark" : "light")"
                let measured = await measureGrid(state, ContentViewInitialState(mode: mode, cardOpen: true),
                                                 size: size, dark: dark, name: name)
                problems += gridProblems(measured, size: size, name: name, captions: captions)
                guard let light else { light = measured; continue }
                for key in Self.sameInBothThemes where light.frames[key] != measured.frames[key] {
                    problems.append("\(name): \(key) \(String(describing: measured.frames[key])) differs from Light \(String(describing: light.frames[key]))")
                }
            }
        }
        return problems
    }

    private func checkGrid(_ mode: AppMode) async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let state = await gridState(mode)
        let problems = await gridRun(state, mode: mode, captions: [], tag: "\(mode)")
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    func testGridTeleport() async throws { try await checkGrid(.teleport) }
    func testGridJump() async throws { try await checkGrid(.jump) }
    func testGridTwoSpot() async throws { try await checkGrid(.twospot) }
    func testGridMultiSpot() async throws { try await checkGrid(.route) }
    func testGridJoystick() async throws { try await checkGrid(.joystick) }

    /// UX-1: while a route runs, the card draws exactly the two run warnings, at every size and in both themes.
    func testGridRunningRoutesDrawOnlyTheRunWarnings() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let warnings = [StopTravelCardText.runSpeedWarning(isRunActive: true),
                        StopTravelCardText.runEditNote(isRunActive: true)].compactMap { $0 }
        XCTAssertEqual(warnings.count, 2, "harness: both run warnings exist")
        var problems: [String] = []
        for mode in [AppMode.twospot, .route] {
            let state = makeState(mode: mode, stops: mode == .twospot ? [stops[0], far] : stops)
            await start(state) { state.stopProgress?.phase == .travelling && state.currentLocation != nil }
            problems += await gridRun(state, mode: mode, captions: warnings, tag: "\(mode)-running")
            XCTAssertEqual(state.stopProgress?.phase, .travelling, "the \(mode) run is still under way in the grid")
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// Every onboarding page in the smallest and a large window, in Light and Dark: the icon, Back and the
    /// primary button stay inside the sheet, and the sheet inside its room.
    func testGridOnboardingPagesInBothThemes() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        var problems: [String] = []
        for step in OnboardingStep.allCases {
            for size in [WindowLayout.minimumContentSize, CGSize(width: 1800, height: 1100)] {
                for dark in [false, true] {
                    closeWindows()
                    MapOverlayFrames.frames = [:]
                    let name = "onboarding-\(step)-\(label(size))-\(dark ? "dark" : "light")"
                    let container = await render(OnboardingView(initialStep: step), size: size, dark: dark, name: "grid-\(name)")
                    for _ in 0..<5 {
                        container.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                        await Task.yield()
                    }
                    let keys = ["onboarding.headerIcon", "onboarding.primary"] + (step == .welcome ? [] : ["onboarding.back"])
                    guard let sheet = MapOverlayFrames.frames["onboarding.sheet"] else {
                        problems.append("\(name): the sheet was not measured"); continue
                    }
                    if !inside(sheet, CGRect(origin: .zero, size: size)) { problems.append("\(name): the sheet \(sheet) is cut by its room") }
                    for key in keys {
                        guard let frame = MapOverlayFrames.frames[key] else { problems.append("\(name): \(key) was not measured"); continue }
                        if !inside(frame, sheet) { problems.append("\(name): \(key) \(frame) is cut by the sheet \(sheet)") }
                    }
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
