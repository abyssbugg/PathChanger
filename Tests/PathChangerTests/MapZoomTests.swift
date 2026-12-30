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
    /// Whether the compared frames held still for five passes before the bound passed (PR 9 review, BL-009).
    let settled: Bool
    /// The text of every caption the window draws (`CardCaption.frameKeyPrefix`).
    var captions: [String] {
        frames.keys.filter { $0.hasPrefix(CardCaption.frameKeyPrefix) }
            .map { String($0.dropFirst(CardCaption.frameKeyPrefix.count)) }.sorted()
    }
}

/// Q7 (master queue v2): every mode's window at the Q2b sizes (`overlayWindowSizes`: 800 x 560, 960 x 640,
/// 1180 x 760, 1440 x 900, 1800 x 1100 and full screen 1728 x 1117), in Light and Dark. Each window keeps its size,
/// the mode card and its Move footer sit inside the window, the card covers none of the title bar, the
/// mode buttons, the zoom buttons or the coordinate footer, Light and Dark lay out the same, and the card
/// draws no caption (UX-1 / D-UX1) except the two run warnings while a route runs. The accessibility
/// audit stays at source level (`UIAccessibilityLabelTests`): the test host exposes no SwiftUI
/// accessibility tree, so live VoiceOver stays on the owner's checklist.
@MainActor
extension GUIArrangementSnapshotTests {
    static let gridSizes = overlayWindowSizes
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
        // Gate 62b642b run 1 measured the Dark card 41 pt (a title bar) taller than Light: a frame recorded while the
        // window was briefly taller. Record every frame again at `size`, then wait until the compared frames hold
        // still for five passes in a row.
        var last: [String: CGRect] = [:]
        var steadyPasses = 0
        let settled = await relayoutAndSettle(container, size: size) {
            let now = MapOverlayFrames.settled
            let complete = Self.sameInBothThemes.allSatisfy { now[$0] != nil }
            steadyPasses = complete && now == last ? steadyPasses + 1 : 0
            last = now
            return steadyPasses >= 5
        }
        return GridMeasurement(frames: MapOverlayFrames.settled, settled: settled)
    }

    private func inside(_ frame: CGRect, _ bounds: CGRect) -> Bool {
        frame.minX >= bounds.minX - 0.5 && frame.maxX <= bounds.maxX + 0.5
            && frame.minY >= bounds.minY - 0.5 && frame.maxY <= bounds.maxY + 0.5
    }

    func gridProblems(_ measured: GridMeasurement, size: CGSize, name: String, captions expected: [String]) -> [String] {
        let bounds = CGRect(origin: .zero, size: size)
        var problems = measured.settled ? [] : ["\(name): the compared frames did not hold still for five passes"]
        guard let card = measured.frames["modeCard"] else { return problems + ["\(name): the mode card was not measured"] }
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

/// One bottom-leading overlay case: the mode, whether its card is open, and the
/// recorded overlay to check.
private struct BottomLeadingCase {
    let name: String
    let mode: AppMode
    let cardOpen: Bool
    let overlay: String
}

/// One window that drew no Legal link: its case, size, the bound it waited, and what MapKit drew instead.
private struct LegalLinkMiss {
    let item: BottomLeadingCase
    let size: CGSize
    let bound: TimeInterval
    let detail: String
}

/// The MapKit attribution check (UI-005) and its helpers, kept here so StopPanelLayoutTests.swift stays under
/// the file-length limit.
extension GUIArrangementSnapshotTests {
    /// Whether a run without MapKit's Legal link in any window fails instead of skipping: only when
    /// `PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION` is exactly "1". xcodebuild hands the test host only
    /// `TEST_RUNNER_`-prefixed variables, without the prefix, so CI sets
    /// `TEST_RUNNER_PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION`; a host that sees the prefixed name counts it too.
    static func requiresMapKitAttribution(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        ["PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION", "TEST_RUNNER_PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION"]
            .contains { environment[$0] == "1" }
    }

    /// How long one window waits for MapKit's Legal link: the full bound, or the short one once a window waited the
    /// full bound for nothing and none has drawn it yet.
    static let fullLegalWait: TimeInterval = 15
    static let shortLegalWait: TimeInterval = 3

    static func legalWaitBound(legalDrawn: Bool, anyWindowWithout: Bool) -> TimeInterval {
        legalDrawn || !anyWindowWithout ? fullLegalWait : shortLegalWait
    }

    /// The windows without a Legal link to measure again with the full bound: once another window drew the link,
    /// a window that waited only the short bound may simply have been slower (PR 9 review).
    fileprivate static func missesToMeasureAgain(_ misses: [LegalLinkMiss], legalDrawn: Bool) -> [LegalLinkMiss] {
        legalDrawn ? misses.filter { $0.bound < fullLegalWait } : []
    }

    fileprivate enum AttributionResult { case harness, drawn, missing(LegalLinkMiss) }

    /// The windows that still drew no Legal link: each that waited only the short bound is measured again with the
    /// full bound before it can fail.
    fileprivate func remainingMisses(_ misses: [LegalLinkMiss], legalDrawn: Bool) async -> [LegalLinkMiss] {
        var remaining = legalDrawn ? misses.filter { $0.bound >= Self.fullLegalWait } : misses
        for miss in Self.missesToMeasureAgain(misses, legalDrawn: legalDrawn) {
            if case .missing(let still) = await checkAttribution(miss.item, size: miss.size, bound: Self.fullLegalWait,
                                                                 again: true) {
                remaining.append(still)
            }
        }
        return remaining
    }

    /// Measures one window, checks its overlay one inset clear of MapKit's logo and Legal link, and says whether
    /// MapKit drew the link within `bound`.
    fileprivate func checkAttribution(_ item: BottomLeadingCase, size: CGSize, bound: TimeInterval,
                                      again: Bool) async -> AttributionResult {
        let state = makeState(mode: item.mode, stops: item.mode == .jump ? [firstStop] : [])
        let name = "attribution-\(item.name)-\(label(size))\(again ? "-again" : "")"
        let measured = await measureOverlays(state, ContentViewInitialState(mode: item.mode, cardOpen: item.cardOpen),
                                             size: size, name: name, legalWait: bound)
        let logo = measured.mapKit["logo"] ?? [], legal = measured.mapKit["legal"] ?? []
        let waited = String(format: "%.1f s", lastLegalWait)
        print("attribution \(item.name) \(label(size)): \(legal.count) Legal link after \(waited) (bound \(Int(bound)) s)")
        guard let overlay = measured.overlays[item.overlay], logo.count == 1, legal.count <= 1,
              let required = measured.requiredInset else {
            XCTFail("harness: \(item.overlay), one logo and at most one Legal link measured (\(item.name), \(label(size))): "
                    + "\(measured); MapKit drew: \(lastMapKitInventory.joined(separator: "; "))")
            return .harness
        }
        var attribution = ["Apple Maps logo": logo]
        let result: AttributionResult
        if legal.isEmpty {
            result = .missing(LegalLinkMiss(item: item, size: size, bound: bound, detail: "\(item.name) \(label(size)) "
                + "after \(waited), MapKit drew: \(lastMapKitInventory.joined(separator: "; "))"))
        } else {
            result = .drawn
            attribution["Legal link"] = legal
        }
        XCTAssertGreaterThanOrEqual(overlay.minX - measured.map.minX, required,
                                    "\(item.overlay) \(overlay) is one inset from the map's leading edge (\(label(size)))")
        for (kind, frames) in attribution {
            let frame = frames[0]
            guard frame.minX < overlay.maxX, overlay.minX < frame.maxX else { continue }
            XCTAssertGreaterThanOrEqual(frame.minY - overlay.maxY, required,
                                        "\(item.overlay) \(overlay) ends one inset above MapKit's \(kind) \(frame) (\(label(size)))")
        }
        return result
    }

    /// PR 9 review (BL-009): a grid window whose compared frames never held still for five passes is reported,
    /// so transient frames are never compared as settled ones.
    func testAGridWindowThatNeverSettledIsAProblem() {
        let size = CGSize(width: 800, height: 560)
        let problems = gridProblems(GridMeasurement(frames: [:], settled: false), size: size, name: "w", captions: [])
        XCTAssertTrue(problems.contains("w: the compared frames did not hold still for five passes"),
                      problems.joined(separator: "\n"))
    }

    /// PR 9 review: the host may also see the variable with the `TEST_RUNNER_` prefix CircleCI sets; only "1" counts.
    func testThePrefixedCIVariableAlsoRequiresMapKitAttribution() {
        XCTAssertTrue(Self.requiresMapKitAttribution(["TEST_RUNNER_PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION": "1"]))
        for value in ["", "0", "true"] {
            XCTAssertFalse(Self.requiresMapKitAttribution(["TEST_RUNNER_PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION": value]), value)
        }
    }

    /// PR 9 review: a window that waited only the short bound and drew no Legal link is measured again with the
    /// full bound once another window drew the link, before it can fail; a window that waited the full bound is not.
    func testOnlyShortWaitsAreMeasuredAgainOnceAnotherWindowDrewTheLegalLink() {
        let item = BottomLeadingCase(name: "joystick", mode: .joystick, cardOpen: false, overlay: "joystickDial")
        let misses = [LegalLinkMiss(item: item, size: CGSize(width: 800, height: 560), bound: Self.fullLegalWait, detail: "a"),
                      LegalLinkMiss(item: item, size: CGSize(width: 960, height: 640), bound: Self.shortLegalWait, detail: "b")]
        XCTAssertEqual(Self.missesToMeasureAgain(misses, legalDrawn: true).map(\.detail), ["b"])
        XCTAssertEqual(Self.missesToMeasureAgain(misses, legalDrawn: false).map(\.detail), [])
        XCTAssertEqual(Self.legalWaitBound(legalDrawn: false, anyWindowWithout: false), Self.fullLegalWait)
        XCTAssertEqual(Self.legalWaitBound(legalDrawn: false, anyWindowWithout: true), Self.shortLegalWait)
        XCTAssertEqual(Self.legalWaitBound(legalDrawn: true, anyWindowWithout: true), Self.fullLegalWait)
    }

    func testOnlyTheExplicitVariableRequiresMapKitAttribution() {
        XCTAssertTrue(Self.requiresMapKitAttribution(["PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION": "1"]))
        for value in ["", "0", "true", "yes", " 1"] {
            XCTAssertFalse(Self.requiresMapKitAttribution(["PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION": value]), value)
        }
        XCTAssertFalse(Self.requiresMapKitAttribution([:]))
        XCTAssertFalse(Self.requiresMapKitAttribution(["CI": "1", "CIRCLECI": "true"]))
    }

    /// Every view under the map view: class, top-left frame, and whether it is hidden or transparent. For harness
    /// failures, so a missing MapKit control shows what MapKit drew instead.
    static func mapKitViewInventory(_ container: NSView) -> [String] {
        var lines: [String] = []
        func walk(_ view: NSView, inMap: Bool) {
            let className = String(describing: type(of: view))
            let inside = inMap || className.contains("MKMapView")
            if inside {
                var frame = view.convert(view.bounds, to: container)
                frame.origin.y = container.bounds.height - frame.maxY
                lines.append("\(className) \(frame)\(view.isHidden ? " hidden" : "")\(view.alphaValue > 0 ? "" : " alpha0")")
            }
            view.subviews.forEach { walk($0, inMap: inside) }
        }
        walk(container, inMap: false)
        return lines
    }

    /// UI-005: the joystick dial and a tall mode card end one inset above MapKit's Apple
    /// Maps logo and Legal link, and one inset from the map's leading edge. On 598ac22 the
    /// dial overlapped the logo and the Jump card covered both at 1180×760.
    /// MapKit draws its Legal link only once its map data has loaded, seconds late on a loaded host (gate 62b642b
    /// run 3; MapKit then drew its logo and no attribution label at all). Each window waits up to 15 s for it, or 3 s
    /// once one waited 15 s for nothing. A window without it still checks the logo; once another window of the run drew
    /// the link, a window that waited only 3 s is measured again with 15 s, and a window still without it fails. If no
    /// window did, this host cannot draw it: the test is skipped with every measured wait (tag
    /// `mapkit-legal-link-unavailable`, the one environmental skip a local gate accepts, owner 2026-12-10), except
    /// when `PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION` is "1" (CI sets it): then it fails.
    func testBottomLeadingOverlaysStayClearOfMapKitsAttribution() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let cases = [
            BottomLeadingCase(name: "joystick", mode: .joystick, cardOpen: false, overlay: "joystickDial"),
            BottomLeadingCase(name: "jump", mode: .jump, cardOpen: true, overlay: "modeCard")
        ]
        var misses: [LegalLinkMiss] = []
        var legalDrawn = false
        for size in Self.overlayWindowSizes {
            for item in cases {
                // Once a first window has waited the full bound for nothing, later windows wait the short bound until
                // one draws the link.
                let bound = Self.legalWaitBound(legalDrawn: legalDrawn, anyWindowWithout: !misses.isEmpty)
                switch await checkAttribution(item, size: size, bound: bound, again: false) {
                case .harness: continue
                case .drawn: legalDrawn = true
                case .missing(let miss): misses.append(miss)
                }
            }
        }
        let withoutLegal = await remainingMisses(misses, legalDrawn: legalDrawn).map(\.detail)
        guard !withoutLegal.isEmpty else { return }
        guard legalDrawn else {
            let measured = withoutLegal.joined(separator: " | ")
            if Self.requiresMapKitAttribution() {
                XCTFail("PATHCHANGER_REQUIRE_MAPKIT_ATTRIBUTION=1 requires MapKit's Legal link, but no window drew it: "
                        + measured)
                return
            }
            // FlowDeck's gate log names a skipped test but not its message; this line carries the reason there.
            print("SKIP mapkit-legal-link-unavailable: \(measured)")
            throw XCTSkip("mapkit-legal-link-unavailable: MapKit drew no Legal link in any window on this host, "
                          + "so its clearance is unmeasured: \(measured)")
        }
        for window in withoutLegal {
            XCTFail("MapKit drew its Legal link in another window of this run but not here: \(window)")
        }
    }
}

@MainActor
final class InteractiveLookAroundLayoutTests: XCTestCase {
    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot().appendingPathComponent(relativePath), encoding: .utf8)
    }

    func testLookAroundUsesInteractiveMKLookAroundViewControllerAndEdgeToEdgeUpperSplitSizing() throws {
        let modesSource = try source("PathChanger/UI/MapLookAroundAndModes.swift")
        let bridgeSource = try source("PathChanger/UI/OrganicSlider.swift")
        let simSource = try source("PathChanger/UI/SimulationView.swift")
        XCTAssertTrue(modesSource.contains("InteractiveLookAroundView(scene: scene)"),
                      "LookAroundOverlayCard must render InteractiveLookAroundView instead of non-interactive LookAroundPreview")
        XCTAssertFalse(modesSource.contains("LookAroundPreview("),
                       "SwiftUI LookAroundPreview letterboxes and disables inline navigation on macOS")
        XCTAssertTrue(bridgeSource.contains("MKLookAroundViewController") && bridgeSource.contains("isNavigationEnabled = true"),
                      "InteractiveLookAroundView must wrap MKLookAroundViewController with navigation enabled")
        // Look Around must sit above mapControlColumn/JoystickControlView and keep leading inset + width cap for status pills.
        let controlsIndex = try XCTUnwrap(simSource.range(of: "mapControlColumn")?.lowerBound)
        let lookAroundIndex = try XCTUnwrap(simSource.range(of: "if lookAround.phase.isVisible")?.lowerBound)
        XCTAssertGreaterThan(lookAroundIndex, controlsIndex,
                             "LookAroundOverlayCard must render above mapControlColumn so map controls never float over the street panorama")
        XCTAssertTrue(simSource.contains(".onChange(of: lookAround.phase.isAvailable)") && simSource.contains("onOpenLookAround?()"),
                      "SimulationView must notify ContentView when Look Around opens so side cards step aside")
        XCTAssertTrue(modesSource.contains(".frame(maxWidth: maxCardSize.width, alignment: .trailing)"),
                      "statusPill must wrap inside maxCardSize.width")

        // Edge-to-edge horizontally, upper-split vertically so the lower map & controls stay visible underneath.
        let standardMap = CGSize(width: 1144, height: 600)
        let normal = LookAroundOverlayCard.cardSize(in: standardMap, isExpanded: false)
        let expanded = LookAroundOverlayCard.cardSize(in: standardMap, isExpanded: true)
        XCTAssertEqual(normal.width, standardMap.width, accuracy: 0.5, "normal card spans full edge-to-edge width")
        XCTAssertEqual(expanded.width, standardMap.width, accuracy: 0.5, "expanded card spans full edge-to-edge width")
        XCTAssertGreaterThanOrEqual(normal.height, 180)
        XCTAssertLessThanOrEqual(normal.height, 280, "normal card leaves lower map and mapControlColumn clear at standard size")
        XCTAssertGreaterThan(expanded.height, normal.height, "expanded card grows taller")
        XCTAssertLessThan(expanded.height, standardMap.height * 0.8, "expanded card still leaves a visible map strip below")

        // Minimum 800x560 map area still fits cleanly without covering the whole map.
        let minMap = CGSize(width: 764, height: 400)
        let minNormal = LookAroundOverlayCard.cardSize(in: minMap, isExpanded: false)
        XCTAssertEqual(minNormal.width, minMap.width, accuracy: 0.5)
        XCTAssertLessThanOrEqual(minNormal.height, minMap.height * 0.5)
    }

    func testSearchClickMonitorAndAutoCloseOnApplyAreWired() throws {
        let content = try source("PathChanger/UI/ContentView.swift")
        let design = try source("PathChanger/UI/DesignSystem.swift")
        let bridge = try source("PathChanger/UI/OrganicSlider.swift")
        XCTAssertTrue(bridge.contains("struct SearchClickMonitor") && bridge.contains(".leftMouseDown") && bridge.contains(".leftMouseUp"),
                      "SearchClickMonitor must capture leftMouseDown and leftMouseUp so first click focuses Search and internal clicks never collapse prematurely")
        XCTAssertTrue(content.contains("SearchClickMonitor(isEnabled: searchMonitorEnabled, onMouseDown: requestSearchFocusFromClick)"),
                      "TextField must attach SearchClickMonitor gated by searchMonitorEnabled")
        XCTAssertTrue(content.contains("searchInternalClickActive"),
                      "ContentView must suppress premature blur-collapse across mouseDown->mouseUp inside Search chrome")
        XCTAssertTrue(content.contains("(!locationRowPlan.searchCollapsed || searchExpanded)"),
                      "searchResults must never float orphaned when collapsed search is closed")
        XCTAssertTrue(content.contains(".onChange(of: searchExpanded) { _, isOpen in showSearchResults = isOpen && !searchService.searchText.isEmpty }"),
                      "reopening Search with a retained query must restore search results visibility")
        XCTAssertTrue(content.contains(".onChange(of: appState.locationSearchDismissRequest) { _, _ in dismissSearch(clearQuery: true) }"),
                      "explicit simulation starts must dismiss Search and clear stale query without firing on background receipts")
        XCTAssertFalse(content.contains(".onChange(of: appState.isSimulating)"),
                       "ContentView must not infer explicit starts from isSimulating transitions")
        let appSource = try source("PathChanger/PathChangerApp.swift")
        XCTAssertTrue(appSource.contains("appState.requestLocationSearchDismiss()") && appSource.contains("requestLocationSearchDismiss()"),
                      "PathChangerApp must trigger locationSearchDismissRequest from Start Simulation and joystick start")
        let state = AppState(startBackgroundServices: false)
        XCTAssertEqual(state.locationSearchDismissRequest, 0)
        state.requestLocationSearchDismiss()
        XCTAssertEqual(state.locationSearchDismissRequest, 1, "requestLocationSearchDismiss must bump token for ContentView")
        // Structural identity guard: recordsMapOverlayFrame must keep if let key inside .background so
        // toggling CollapsedSearchButton.isExpanded never destroys the Button mid-click.
        let recStart = try XCTUnwrap(design.range(of: "func recordsMapOverlayFrame(_ key: String?)"))
        let recEnd = try XCTUnwrap(design.range(of: "func collectsMapOverlayFrames()", range: recStart.upperBound..<design.endIndex))
        let recBody = String(design[recStart.lowerBound..<recEnd.lowerBound])
        XCTAssertTrue(recBody.contains("background {\n            if let key"),
                      "recordsMapOverlayFrame must keep self structurally invariant when key toggles")
        let applyStart = try XCTUnwrap(content.range(of: "private func applyPlace("))
        let applyEnd = try XCTUnwrap(content.range(of: "private func commitSearch()", range: applyStart.upperBound..<content.endIndex))
        let applyBody = String(content[applyStart.lowerBound..<applyEnd.lowerBound])
        XCTAssertTrue(applyBody.contains("dismissSearch(clearQuery: true)"),
                      "applyPlace must auto-close Search and clear stale query as soon as a location is applied")
        let moveStart = try XCTUnwrap(content.range(of: "private func performMove()"))
        let moveEnd = try XCTUnwrap(content.range(of: "private func handleErrorAction(", range: moveStart.upperBound..<content.endIndex))
        let moveBody = String(content[moveStart.lowerBound..<moveEnd.lowerBound])
        XCTAssertTrue(moveBody.contains("dismissSearch(clearQuery: true)"),
                      "performMove must also close Search and clear stale query when starting movement")
    }

    @MainActor
    func testSearchClickMonitorDispatchesInsideClicksSuppressesDisabledAndCompletesDragOffMouseUp() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Dispatches synthetic NSEvent clicks through a real NSWindow.")
        var downCount = 0
        var upCount = 0
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        let monitorView = SearchClickMonitor.MonitorView(
            isEnabled: true,
            onMouseDown: { downCount += 1 },
            onMouseUpAfterDown: { upCount += 1 }
        )
        monitorView.frame = NSRect(x: 20, y: 20, width: 100, height: 40)
        window.contentView?.addSubview(monitorView)
        window.layoutIfNeeded()
        // Let AppKit finish realizing the window and drain any stale mouse events left by earlier tests.
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        while NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp], until: nil, inMode: .default, dequeue: true) != nil {}
        XCTAssertGreaterThan(window.windowNumber, 0, "ordered window must have a valid windowNumber")

        var nextEventNumber = 100
        func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
            nextEventNumber += 1
            let expectedNumber = nextEventNumber
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: expectedNumber, clickCount: 1, pressure: 1
            ))
            XCTAssertTrue(event.window === window, "synthetic event must resolve to the target test window")
            NSApp.postEvent(event, atStart: true)
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline {
                guard let dequeued = NSApp.nextEvent(
                    matching: [.leftMouseDown, .leftMouseUp],
                    until: deadline,
                    inMode: .default,
                    dequeue: true
                ) else { break }
                NSApp.sendEvent(dequeued)
                if dequeued.eventNumber == expectedNumber { return }
            }
            XCTFail("timed out waiting for synthetic mouse event #\(expectedNumber) to dequeue")
        }

        func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        // Outside click is ignored.
        try send(.leftMouseDown, at: NSPoint(x: 250, y: 150))
        try send(.leftMouseUp, at: NSPoint(x: 250, y: 150))
        await drainMainQueue()
        XCTAssertEqual(downCount, 0)
        XCTAssertEqual(upCount, 0)

        // Inside click fires onMouseDown, and dragging off before mouseUp still fires onMouseUpAfterDown.
        try send(.leftMouseDown, at: NSPoint(x: 50, y: 35))
        XCTAssertEqual(downCount, 1)
        try send(.leftMouseUp, at: NSPoint(x: 260, y: 160))
        await drainMainQueue()
        XCTAssertEqual(upCount, 1, "dragging off before mouseUp must still trigger onMouseUpAfterDown so internal-click state never sticks")

        // Disabled monitor (e.g. OrganicSettingsSheet covering window) ignores clicks inside bounds.
        monitorView.isEnabled = false
        try send(.leftMouseDown, at: NSPoint(x: 50, y: 35))
        try send(.leftMouseUp, at: NSPoint(x: 50, y: 35))
        await drainMainQueue()
        XCTAssertEqual(downCount, 1, "disabled SearchClickMonitor must ignore clicks behind Settings")
        XCTAssertEqual(upCount, 1)

        // Unmounting mid-down (e.g. searchResults disappearing before mouseUp) must still invoke onMouseUpAfterDown,
        // and subsequent clicks after removal must not fire.
        monitorView.isEnabled = true
        try send(.leftMouseDown, at: NSPoint(x: 50, y: 35))
        XCTAssertEqual(downCount, 2)
        monitorView.removeFromSuperview()
        await drainMainQueue()
        XCTAssertEqual(upCount, 2, "unmounting mid-down must flush onMouseUpAfterDown so searchInternalClickActive never leaks")
        try send(.leftMouseDown, at: NSPoint(x: 50, y: 35))
        XCTAssertEqual(downCount, 2, "removed SearchClickMonitor must not fire")
    }

    func testInteractiveLookAroundCoordinatorDoesNotResetSameSceneOnRedraw() throws {
        let bridge = try source("PathChanger/UI/OrganicSlider.swift")
        let updateStart = try XCTUnwrap(bridge.range(of: "func updateNSViewController("))
        let updateEnd = try XCTUnwrap(bridge.range(of: "struct SearchClickMonitor", range: updateStart.upperBound..<bridge.endIndex))
        let updateBody = String(bridge[updateStart.lowerBound..<updateEnd.lowerBound])
        XCTAssertTrue(updateBody.contains("if context.coordinator.shouldApplyScene(scene) {\n            nsViewController.scene = scene\n        }"),
                      "updateNSViewController must guard scene assignment through coordinator.shouldApplyScene")
        final class SceneToken {}
        let coordinator = InteractiveLookAroundView.Coordinator()
        let first = SceneToken()
        let second = SceneToken()
        XCTAssertTrue(coordinator.shouldApplyScene(first), "first scene must be applied")
        XCTAssertFalse(coordinator.shouldApplyScene(first), "same scene reference must not re-assign MKLookAroundViewController.scene copy on redraw")
        XCTAssertTrue(coordinator.shouldApplyScene(second), "a newly fetched scene must update the controller")
        XCTAssertFalse(coordinator.shouldApplyScene(second), "subsequent redraws of the new scene must preserve camera orientation")
    }

    func testLookAroundAppleMapsURLValidatesCoordinateAndBuildsUnifiedLookAroundLink() throws {
        let valid = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
        let url = try XCTUnwrap(LookAroundExternalURL.appleMapsURL(for: valid))
        XCTAssertEqual(url.absoluteString, "https://maps.apple.com/look-around?coordinate=37.774900,-122.419400")

        // Valid extreme bounds, sub-unit negative values, and negative-zero / microdegree rounding.
        let minBound = try XCTUnwrap(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: -90, longitude: -180)))
        XCTAssertEqual(minBound.absoluteString, "https://maps.apple.com/look-around?coordinate=-90.000000,-180.000000")
        let maxBound = try XCTUnwrap(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 90, longitude: 180)))
        XCTAssertEqual(maxBound.absoluteString, "https://maps.apple.com/look-around?coordinate=90.000000,180.000000")
        let zeroURL = try XCTUnwrap(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: -0.0, longitude: -0.0000001)))
        XCTAssertEqual(zeroURL.absoluteString, "https://maps.apple.com/look-around?coordinate=0.000000,0.000000")
        let subUnit = try XCTUnwrap(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: -0.000001, longitude: 0.0005)))
        XCTAssertEqual(subUnit.absoluteString, "https://maps.apple.com/look-around?coordinate=-0.000001,0.000500")

        // Out-of-range and non-finite coordinates must never build a malformed URL.
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 95, longitude: 0)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: -91, longitude: 0)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 0, longitude: -181)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 0, longitude: 181)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: .nan, longitude: 0)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 0, longitude: .infinity)))
        XCTAssertNil(LookAroundExternalURL.appleMapsURL(for: LocationCoordinate(latitude: 0, longitude: -.infinity)))

        // Opener helper forwards valid Look Around URL and skips opener for invalid coordinates.
        var openedURLs: [URL] = []
        XCTAssertTrue(LookAroundExternalURL.openInAppleMaps(valid, opener: { openedURLs.append($0); return true }))
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://maps.apple.com/look-around?coordinate=37.774900,-122.419400"])
        XCTAssertFalse(LookAroundExternalURL.openInAppleMaps(valid, opener: { _ in false }))
        XCTAssertFalse(LookAroundExternalURL.openInAppleMaps(LocationCoordinate(latitude: .nan, longitude: 0), opener: {
            openedURLs.append($0)
            return true
        }))
        XCTAssertEqual(openedURLs.count, 1, "invalid coordinate must never invoke URL opener")

        // Controller surfaces an explicit error when Apple Maps fails to open and clears it on success/dismiss.
        let controller = LookAroundController()
        XCTAssertNil(controller.openInMapsError)
        XCTAssertFalse(controller.openInAppleMaps(valid, opener: { _ in false }))
        XCTAssertFalse((controller.openInMapsError ?? "").isEmpty, "failed launch must publish a user-facing error")
        XCTAssertTrue(controller.openInAppleMaps(valid, opener: { _ in true }))
        XCTAssertNil(controller.openInMapsError, "successful launch must clear prior open error")
        XCTAssertFalse(controller.openInAppleMaps(valid, opener: { _ in false }))
        controller.dismiss()
        XCTAssertNil(controller.openInMapsError, "dismissing Look Around must clear openInMapsError")
    }

    func testLookAroundOpenInMapsButtonLocalizationsAndHonestCommentAreWired() throws {
        let modes = try source("PathChanger/UI/MapLookAroundAndModes.swift")
        let slider = try source("PathChanger/UI/OrganicSlider.swift")
        let englishData = try Data(contentsOf: repoRoot().appendingPathComponent("PathChanger/Resources/en.lproj/Localizable.strings"))
        let japaneseData = try Data(contentsOf: repoRoot().appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"))
        let englishStrings = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: englishData, format: nil) as? [String: String]
        )
        let japaneseStrings = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: japaneseData, format: nil) as? [String: String]
        )
        for (key, expectedEnglish) in [
            ("map.lookAround.openInMaps", "Open in Maps"),
            ("map.lookAround.openInMapsFailed", "Couldn't open Apple Maps.")
        ] {
            let englishValue = try XCTUnwrap(englishStrings[key], "Missing en localization for \(key)")
            let japaneseValue = try XCTUnwrap(japaneseStrings[key], "Missing ja localization for \(key)")
            XCTAssertEqual(englishValue, expectedEnglish)
            XCTAssertFalse(japaneseValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertNotEqual(japaneseValue, englishValue, "Japanese localization for \(key) must be translated")
        }

        XCTAssertTrue(modes.contains("identifier: \"map.lookAround.openInMaps\""), "LookAroundOverlayCard must expose an Open in Maps button with accessibility identifier")
        XCTAssertTrue(modes.contains("controller.openInAppleMaps(coordinate)"), "Open in Maps button must delegate to controller.openInAppleMaps")
        XCTAssertTrue(modes.contains("LookAroundOpenErrorBanner"), "LookAroundOverlayCard must render LookAroundOpenErrorBanner when Maps fails to open")
        XCTAssertTrue(modes.contains(".help(label)") && modes.contains(".accessibilityLabel(label)") && modes.contains(".accessibilityIdentifier(identifier)"),
                      "cardIconButton must wire help tooltip, accessibilityLabel, and accessibilityIdentifier")
        // Verify LookAroundExternalURL uses pure ASCII integer formatting with no Locale/String(format:) dependency.
        let urlStart = try XCTUnwrap(slider.range(of: "enum LookAroundExternalURL"))
        let urlEnd = try XCTUnwrap(slider.range(of: "extension LookAroundController", range: urlStart.upperBound..<slider.endIndex))
        let urlBody = String(slider[urlStart.lowerBound..<urlEnd.lowerBound])
        XCTAssertFalse(urlBody.contains("String(format:"), "LookAroundExternalURL must not rely on locale-sensitive String(format:)")
        XCTAssertFalse(slider.contains("Fills its frame edge-to-edge with full 360° pan and street walk."),
                       "InteractiveLookAroundView doc comment must accurately reflect Apple macOS MapKit preview behavior")
    }
}
