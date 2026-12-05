//
//  ScrollCueLayoutTests.swift
//  PathChangerTests
//
//  UI-002/UI-003/UI-004: overflowing panels and lists show a persistent scroller.
//  Moved unchanged from StopPanelLayoutTests.swift so that file stays under its size limit.
//

import XCTest
import SwiftUI
import AppKit
@testable import PathChanger

// MARK: - UI-002/UI-003: overflow shows a persistent scroller; the Settings panel fits

/// Scroll views whose content is taller than the visible area.
@MainActor
private func overflowingScrollViews(in view: NSView) -> [NSScrollView] {
    var found: [NSScrollView] = []
    if let scroll = view as? NSScrollView, let document = scroll.documentView,
       document.frame.height > scroll.contentView.bounds.height + 1 {
        found.append(scroll)
    }
    for subview in view.subviews { found += overflowingScrollViews(in: subview) }
    return found
}

@MainActor
private func describe(_ scroll: NSScrollView) -> String {
    "autohidesScrollers=\(scroll.autohidesScrollers) scrollerStyle=\(scroll.scrollerStyle.rawValue) " +
    "document=\(scroll.documentView?.frame.size ?? .zero) visible=\(scroll.contentView.bounds.size)"
}

@MainActor
final class PersistentScrollCueTests: XCTestCase {
    private var windows: [NSWindow] = []
    private var states: [AppState] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []; states = []
        try await super.tearDown()
    }

    private func host<V: View>(_ view: V, size: CGSize, titled: Bool = false) async -> NSView {
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        let window = titled ? TestAppWindow.make(size: size)
            : NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                       styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        windows.append(window)
        window.setContentSize(size)
        for _ in 0..<8 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
        }
        if titled { await TestAppWindow.settle(window, hosting, size: size) }
        return container
    }

    private func makeState(mode: AppMode, stopCount: Int) -> AppState {
        let state = AppState(startBackgroundServices: false)
        states.append(state)
        state.activeMode = mode
        for index in 0..<stopCount {
            state.stageLocation(LocationCoordinate(latitude: 35.68 + Double(index) * 0.0009, longitude: 139.76), for: mode)
        }
        return state
    }

    /// The scroller of an overflowing region must stay shown (macOS overlay scrollers that
    /// auto-hide are invisible until the user scrolls, so nothing says there is more).
    private func assertPersistentScroller(in root: NSView, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let overflowing = overflowingScrollViews(in: root)
        XCTAssertFalse(overflowing.isEmpty, "harness: \(what) overflows at this size", file: file, line: line)
        for scroll in overflowing {
            XCTAssertFalse(scroll.autohidesScrollers, "\(what): the overflow scroller must not auto-hide; \(describe(scroll))", file: file, line: line)
            XCTAssertEqual(scroll.scrollerStyle, .legacy, "\(what): the overflow scroller must be the always-visible style; \(describe(scroll))", file: file, line: line)
        }
    }

    /// The map area of the smallest window (760 pt minus the title-bar row); on 1cd6de9
    /// every stop card overflows here (Jump 12 stops 1164 pt, Two-Spot 619 pt, Multi-Spot
    /// 24 stops 1521 pt of content in a 392 pt region) with an auto-hiding overlay scroller.
    private func assertModeCardShowsAPersistentScroller(_ mode: AppMode, stops: Int,
                                                        file: StaticString = #filePath, line: UInt = #line) async {
        let state = makeState(mode: mode, stopCount: stops)
        XCTAssertEqual(state.route.stops(for: mode).count, stops, "harness: stops staged", file: file, line: line)
        let card = ZStack(alignment: .topLeading) {
            ModeContextCard(mode: .constant(mode), latitudeInput: .constant(""), longitudeInput: .constant(""),
                            address: "Tap the map", onClose: {}, onMove: {}, onCommitCoords: {})
                .padding(ModeContextCard.placementInsets)
        }
        .environmentObject(state)
        .environmentObject(TunneldManager.shared)
        let root = await host(card, size: CGSize(width: 368, height: WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight))
        assertPersistentScroller(in: root, "\(mode.rawValue) card", file: file, line: line)
    }

    func testAnOverflowingJumpCardShowsAPersistentScroller() async {
        await assertModeCardShowsAPersistentScroller(.jump, stops: 12)
    }

    func testAnOverflowingTwoSpotCardShowsAPersistentScroller() async {
        await assertModeCardShowsAPersistentScroller(.twospot, stops: 2)
    }

    func testAnOverflowingMultiSpotCardShowsAPersistentScroller() async {
        await assertModeCardShowsAPersistentScroller(.route, stops: 24)
    }

    func testOverflowingSettingsPanelShowsAPersistentScroller() async {
        let state = makeState(mode: .teleport, stopCount: 0)
        let sheet = OrganicSettingsSheet(isPresented: .constant(true), appearanceRaw: .constant("dark"))
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
        let root = await host(sheet, size: CGSize(width: WindowLayout.minimumContentSize.width,
                                                  height: WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight))
        assertPersistentScroller(in: root, "Settings panel")
    }

    /// UX-4: the Settings window is gone (it asked for 1494 pt on 1cd6de9, UI-003). ⌘, sets
    /// `isSettingsPanelShown`; the window then shows the panel inside the minimum window.
    func testTheSettingsFlagShowsThePanelInsideTheMinimumWindow() async {
        let state = makeState(mode: .teleport, stopCount: 0)
        MapOverlayFrames.frames = [:]
        let window = ContentView(initialState: ContentViewInitialState(mode: .teleport, cardOpen: false))
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
        let size = WindowLayout.minimumContentSize
        let root = await host(window, size: size, titled: true)
        XCTAssertNil(MapOverlayFrames.frames["settingsPanel"], "harness: the panel starts closed")
        state.isSettingsPanelShown = true
        for _ in 0..<10 {
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            await Task.yield()
        }
        let panel = MapOverlayFrames.frames["settingsPanel"] ?? .null
        XCTAssertFalse(panel.isNull, "the flag ⌘, sets shows the panel")
        let margin = OrganicSettingsSheet.windowMargin
        XCTAssertTrue(panel.isNull || panel.height <= size.height - 2 * margin + 0.5,
                      "the panel \(panel) fits the minimum window less its margins")
        XCTAssertTrue(state.isSettingsPanelShown, "the window keeps the flag set while the panel is shown")
    }

    /// UX-5: the window buttons sit in the title-bar row, which is one line at the top of the
    /// window: no empty band above it (on d96f937 a 32 pt band held only the buttons), the
    /// buttons vertically centred in the row with the system's spacing, the tunnel section
    /// on the window's centre line and theme/settings at the far right.
    func testTheTitleBarIsOneLineWithTheWindowButtons() async throws {
        let state = makeState(mode: .teleport, stopCount: 0)
        MapOverlayFrames.frames = [:]
        let content = ContentView(initialState: ContentViewInitialState(mode: .teleport, cardOpen: false))
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
        let spacing = try XCTUnwrap(TestAppWindow.defaultButtonSpacing(), "harness: a plain titled window has buttons")
        let root = await host(content, size: WindowLayout.minimumContentSize, titled: true)
        let window = try XCTUnwrap(root.window)
        XCTAssertTrue(WindowChrome.isApplied(to: window), "the window has the one-line title bar")
        for size in [WindowLayout.minimumContentSize, CGSize(width: 1800, height: 1100)] {
            window.setContentSize(size)
            await TestAppWindow.settle(window, root, size: size)
            let name = "\(Int(size.width))x\(Int(size.height))"
            XCTAssertEqual(window.frame.height, size.height, accuracy: 0.5, "\(name): no band above the content")
            XCTAssertEqual(window.frame.height - window.contentLayoutRect.height, WindowChrome.titleBarHeight,
                           accuracy: 0.5, "\(name): the native title bar is the row's height")
            let bar = MapOverlayFrames.frames["titleBar"] ?? .null
            let centre = MapOverlayFrames.frames["titleBar.centre"] ?? .null
            let trailing = MapOverlayFrames.frames["titleBar.trailing"] ?? .null
            XCTAssertFalse(bar.isNull || centre.isNull || trailing.isNull, "\(name): the row's sections are measured")
            guard !bar.isNull, !centre.isNull, !trailing.isNull else { continue }
            XCTAssertEqual(bar.minY, 0, accuracy: 0.5, "\(name): the row is the top of the window")
            XCTAssertEqual(bar.height, WindowChrome.titleBarHeight, accuracy: 0.5, "\(name): the row height")
            let buttons = TestAppWindow.buttonFrames(window)
            XCTAssertEqual(buttons.count, 3, "\(name): close, minimise and zoom")
            guard buttons.count == 3 else { continue }
            for button in buttons {
                XCTAssertEqual(button.midY, bar.midY, accuracy: 0.5, "\(name): \(button) is centred in the row \(bar)")
            }
            XCTAssertGreaterThanOrEqual(buttons[0].minX, 12, "\(name): the buttons have room from the window edge")
            XCTAssertEqual(buttons[1].minX - buttons[0].minX, spacing, accuracy: 0.5, "\(name): system spacing")
            XCTAssertEqual(buttons[2].minX - buttons[1].minX, spacing, accuracy: 0.5, "\(name): system spacing")
            XCTAssertEqual(centre.midX, size.width / 2, accuracy: 1, "\(name): the tunnel section is on the centre line")
            XCTAssertLessThan(buttons[2].maxX, centre.minX, "\(name): the buttons do not overlap the tunnel section")
            XCTAssertLessThan(centre.maxX, trailing.minX, "\(name): the tunnel section does not overlap theme/settings")
            XCTAssertGreaterThanOrEqual(trailing.maxX, size.width - 60, "\(name): theme and settings are at the far right")
            // A click in the row reaches the content (the tunnel button), not an AppKit band.
            let frameView = try XCTUnwrap(window.contentView?.superview)
            let hit = frameView.hitTest(NSPoint(x: centre.midX, y: window.frame.height - centre.midY))
            XCTAssertTrue(hit.map { $0.isDescendant(of: root) } ?? false, "\(name): the row's controls take clicks")
        }
    }
}

/// The app's main window as `.windowStyle(.hiddenTitleBar)` builds it: titled, with the
/// content under a transparent, title-less title bar. ContentView adds the rest (UX-5).
enum TestAppWindow {
    /// A shown titled window is clamped to the screen; the layout sizes (1800×1100) can be
    /// taller than this Mac's screen, so the test window keeps the size it is given.
    final class Unclamped: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    @MainActor
    static func make(size: CGSize) -> NSWindow {
        let window = Unclamped(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // AppKit lays out the title bar only for a window on screen; it is shown fully transparent.
        window.alphaValue = 0
        return window
    }

    /// Shows the window and lays it out again at `size` once ContentView has changed its title bar.
    @MainActor
    static func settle(_ window: NSWindow, _ view: NSView, size: CGSize) async {
        if !window.isVisible { window.orderFront(nil) }
        window.setContentSize(size)
        for _ in 0..<8 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
        }
    }

    /// Close, minimise and zoom in top-left coordinates of the window.
    @MainActor
    static func buttonFrames(_ window: NSWindow) -> [CGRect] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { type in
            guard let button = window.standardWindowButton(type) else { return nil }
            var frame = button.convert(button.bounds, to: nil)
            frame.origin.y = window.frame.height - frame.maxY
            return frame
        }
    }

    /// The distance between neighbouring buttons in a plain titled window.
    @MainActor
    static func defaultButtonSpacing() -> CGFloat? {
        let window = make(size: CGSize(width: 400, height: 300))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let frames = buttonFrames(window)
        guard frames.count == 3 else { return nil }
        return frames[1].minX - frames[0].minX
    }
}

// MARK: - UI-004: Saved & History lists show a persistent scroller; the card stays inside

@MainActor
final class SavedPlacesCardLayoutTests: XCTestCase {
    /// One fixed throwaway suite (never the user's preferences, never a UUID name).
    private static let suiteName = "PathChangerTests.SavedPlacesCardLayout"
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        UserDefaults(suiteName: Self.suiteName)?.removePersistentDomain(forName: Self.suiteName)
        try await super.tearDown()
    }

    private func makeManager(favorites: Int = 0, places: Int = 0, recents: Int = 0) -> LocationFavoritesManager {
        let suite = UserDefaults(suiteName: Self.suiteName)!
        suite.removePersistentDomain(forName: Self.suiteName)
        let manager = LocationFavoritesManager(defaults: suite)
        manager.clearFavorites()
        let name = "A rather long saved place name that has to truncate in the row"
        for index in 0..<favorites {
            manager.addFavorite(name: "\(name) \(index)", coordinate: LocationCoordinate(latitude: 10 + Double(index) * 0.01, longitude: 20))
        }
        for index in 0..<places {
            manager.rememberPlace(name: "\(name) \(index)", coordinate: LocationCoordinate(latitude: -10 - Double(index) * 0.01, longitude: 30))
        }
        for index in 0..<recents {
            manager.recordRecent(name: "\(name) \(index)", coordinate: LocationCoordinate(latitude: 40 + Double(index) * 0.01, longitude: 50))
        }
        return manager
    }

    /// Places the card the way ContentView does (leading/top placement insets in the map area).
    private func layOut(_ manager: LocationFavoritesManager, tab: SavedTab, mapHeight: CGFloat) async -> (root: NSView, card: CGRect) {
        var cardFrame = CGRect.zero
        let host = ZStack(alignment: .topLeading) {
            Color.clear
            SavedPlacesCard(favorites: manager, tab: .constant(tab), onSelect: { _, _ in }, onClose: {})
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: SavedCardFrameKey.self, value: proxy.frame(in: .named("savedHost")))
                })
                .padding(.leading, ModeContextCard.placementInsets.leading)
                .padding(.top, ModeContextCard.placementInsets.top)
        }
        .coordinateSpace(name: "savedHost")
        .onPreferenceChange(SavedCardFrameKey.self) { cardFrame = $0 }
        let size = CGSize(width: 600, height: mapHeight)
        let hosting = NSHostingView(rootView: host)
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        windows.append(window)
        window.setContentSize(size)
        for _ in 0..<8 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
        }
        return (container, cardFrame)
    }

    /// The map area of the smallest window (760 pt minus the title-bar row).
    private static let minimumMapHeight = WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight

    private func assertListShowsAPersistentScroller(_ manager: LocationFavoritesManager, tab: SavedTab,
                                                    file: StaticString = #filePath, line: UInt = #line) async {
        let layout = await layOut(manager, tab: tab, mapHeight: Self.minimumMapHeight)
        let overflowing = overflowingScrollViews(in: layout.root)
        XCTAssertFalse(overflowing.isEmpty, "harness: the \(tab.rawValue) list overflows", file: file, line: line)
        for scroll in overflowing {
            XCTAssertFalse(scroll.autohidesScrollers, "\(tab.rawValue): the overflow scroller must not auto-hide; \(describe(scroll))", file: file, line: line)
            XCTAssertEqual(scroll.scrollerStyle, .legacy, "\(tab.rawValue): the overflow scroller must be the always-visible style; \(describe(scroll))", file: file, line: line)
        }
    }

    func testAnOverflowingFavoritesListShowsAPersistentScroller() async {
        await assertListShowsAPersistentScroller(makeManager(favorites: 50), tab: .favorites)
    }

    func testAnOverflowingPlacesListShowsAPersistentScroller() async {
        await assertListShowsAPersistentScroller(makeManager(places: 50), tab: .places)
    }

    func testAnOverflowingRecentListShowsAPersistentScroller() async {
        await assertListShowsAPersistentScroller(makeManager(recents: 14), tab: .recent)
    }

    /// Regression guard (passes on 1cd6de9 by design: UI-004 sizing was not reproduced there):
    /// the longest list keeps the card one map overlay inset inside the map's bottom edge,
    /// and at the smallest map the window allows, above MapKit's logo and Legal row
    /// (UI-005). The shorter map is below the window's minimum: there the card is held to the
    /// map edge and its list scrolls; the full inset is guaranteed only at or above the window
    /// minimum (owner, UX-3 option A, 2026-12-04).
    func testTheSavedCardStaysInsideTheBottomInsetWithTheLongestList() async {
        let manager = makeManager(favorites: 50)
        for height in [Self.minimumMapHeight, Self.minimumMapHeight - 198] {
            let layout = await layOut(manager, tab: .favorites, mapHeight: height)
            XCTAssertGreaterThan(layout.card.height, 0, "harness: card measured at \(height)")
            let bottom = height >= Self.minimumMapHeight ? height - MapOverlayLayout.inset : height
            XCTAssertLessThanOrEqual(layout.card.maxY, bottom + 0.5,
                                     "the Saved card \(layout.card) must end above \(bottom) in a \(height) pt map")
            if height < Self.minimumMapHeight {
                XCTAssertFalse(overflowingScrollViews(in: layout.root).isEmpty, "below the minimum the longest list scrolls")
            }
            if height >= Self.minimumMapHeight {
                XCTAssertLessThanOrEqual(layout.card.maxY, height - MapOverlayLayout.bottomLeadingClearance + 0.5,
                                         "the Saved card \(layout.card) must end above MapKit's attribution row of a \(height) pt map")
            }
        }
    }
}

private struct SavedCardFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// UX-3 (D-UX4) source structure: each bar goes through the one bar style (own background,
/// border and shadow), and Saved & History left the mode selector for the status bar.
final class LocationPanelBarsSourceTests: XCTestCase {
    private func source(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func body(of start: String, until end: String, in text: String) -> String? {
        guard let startRange = text.range(of: start),
              let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else { return nil }
        return String(text[startRange.lowerBound..<endRange.lowerBound])
    }

    func testEachBarHasItsOwnBackgroundBorderAndShadowAndSavedHistoryIsInTheStatusBar() throws {
        let content = try source("PathChanger/UI/ContentView.swift")
        let design = try source("PathChanger/UI/DesignSystem.swift")
        var problems: [String] = []
        let style = body(of: "func locationBar(", until: "\n    }\n", in: design) ?? ""
        for part in [".background(", ".overlay(", ".shadow(", ".recordsMapOverlayFrame("] where !style.contains(part) {
            problems.append("the bar style lacks \(part)")
        }
        for (bar, key) in [("searchBarPanel", "locationBar.search"), ("modeBarPanel", "locationBar.modes"),
                           ("statusBarPanel", "locationBar.status")] {
            let text = body(of: "private var \(bar): some View", until: "\n    }\n", in: content) ?? ""
            if !text.contains(".locationBar(\"\(key)\"") { problems.append("\(bar) is not drawn as its own bar") }
        }
        let panel = body(of: "private var locationPanel: some View", until: "\n    }\n", in: content) ?? ""
        if !panel.contains("VStack(spacing: LocationPanelMetrics.barSpacing)") { problems.append("the bars are not stacked barSpacing apart") }
        let pill = body(of: "private var modePill: some View", until: "private var savedHistoryButton", in: content) ?? ""
        if pill.contains("location.savedHistory") || pill.contains("savedHistoryButton") { problems.append("Saved & History is still in the mode bar") }
        let modeBar = body(of: "private var modeBarPanel: some View", until: "\n    }\n", in: content) ?? ""
        if modeBar.isEmpty || modeBar.contains("savedHistoryButton") { problems.append("Saved & History is in the mode bar panel") }
        let status = body(of: "private var statusBarPanel: some View", until: "\n    }\n", in: content) ?? ""
        if !status.contains("savedHistoryButton") { problems.append("Saved & History is not in the status bar") }
        let saved = body(of: "private var savedHistoryButton: some View", until: "private var handleButton", in: content) ?? ""
        for part in ["savedOpen.toggle()", ".help(NSLocalizedString(\"location.savedHistory\"",
                     ".accessibilityLabel(NSLocalizedString(\"location.savedHistory\""] where !saved.contains(part) {
            problems.append("savedHistoryButton lacks \(part)")
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
