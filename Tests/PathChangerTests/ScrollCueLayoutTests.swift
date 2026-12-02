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

// MARK: - UI-002/UI-003: overflow shows a persistent scroller; the Settings window fits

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

    private func host<V: View>(_ view: V, size: CGSize) async -> NSView {
        let hosting = NSHostingView(rootView: view)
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

    /// The map area of the smallest window (760 pt minus the 56 pt title bar); on 1cd6de9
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
        let root = await host(card, size: CGSize(width: 368, height: WindowLayout.minimumContentSize.height - 56))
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
                                                  height: WindowLayout.minimumContentSize.height - 56))
        assertPersistentScroller(in: root, "Settings panel")
    }

    /// The Settings window opens at its content's ideal height; it must fit the app's own
    /// minimum window height (it asked for 1494 pt on 1cd6de9).
    func testTheSettingsWindowIdealHeightFitsTheMinimumWindowHeight() {
        let state = makeState(mode: .teleport, stopCount: 0)
        let hosting = NSHostingView(rootView: SettingsView()
            .environmentObject(state)
            .defaultAppStorage(AppPreferences.store))
        let ideal = hosting.fittingSize
        XCTAssertTrue(ideal.width > 0 && ideal.height > 0, "harness: the Settings content was measured (\(ideal))")
        XCTAssertLessThanOrEqual(ideal.height, WindowLayout.minimumContentSize.height,
                                 "the Settings window's ideal height \(ideal.height) must fit the minimum window height")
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

    /// The map area of the smallest window (760 pt minus the 56 pt title bar).
    private static let minimumMapHeight = WindowLayout.minimumContentSize.height - 56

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
    /// (UI-005). The shorter map is below the window's minimum, so the fixed-height card is
    /// only held to the edge inset there.
    func testTheSavedCardStaysInsideTheBottomInsetWithTheLongestList() async {
        let manager = makeManager(favorites: 50)
        for height in [Self.minimumMapHeight, Self.minimumMapHeight - 198] {
            let layout = await layOut(manager, tab: .favorites, mapHeight: height)
            XCTAssertGreaterThan(layout.card.height, 0, "harness: card measured at \(height)")
            XCTAssertLessThanOrEqual(layout.card.maxY, height - MapOverlayLayout.inset + 0.5,
                                     "the Saved card \(layout.card) must end inside the bottom inset of a \(height) pt map")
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
