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
        let sheet = OrganicSettingsSheet(isPresented: .constant(true))
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
        let root = await host(sheet, size: CGSize(width: WindowLayout.minimumContentSize.width,
                                                  height: WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight))
        assertPersistentScroller(in: root, "Settings panel")
    }

    func testNonOverflowingModeCardsDoNotReserveDeadLegacyScrollerAndOverflowingCardsReserveInset() async throws {
        // Teleport and Joystick fit comfortably inside a normal window: they must not show a dead
        // 15 pt legacy scroller column that clips Longitude / Speed / Smooth corners.
        for mode in [AppMode.teleport, .joystick] {
            let state = makeState(mode: mode, stopCount: 0)
            let card = ZStack(alignment: .topLeading) {
                ModeContextCard(mode: .constant(mode), latitudeInput: .constant("35.680900"),
                                longitudeInput: .constant("139.761100"), address: "Tap the map",
                                onClose: {}, onMove: {}, onCommitCoords: {})
                    .padding(ModeContextCard.placementInsets)
            }
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
            let root = await host(card, size: CGSize(width: 400, height: 740))
            XCTAssertTrue(overflowingScrollViews(in: root).isEmpty, "harness: \(mode.rawValue) fits without overflow")
            let scrolls = allScrollViews(in: root)
            XCTAssertFalse(scrolls.isEmpty, "harness: \(mode.rawValue) has a scroll view")
            for scroll in scrolls {
                XCTAssertTrue(scroll.autohidesScrollers,
                              "\(mode.rawValue) does not overflow, so its scroller must auto-hide instead of reserving a dead 15 pt column")
                XCTAssertEqual(scroll.contentView.bounds.width, scroll.bounds.width, accuracy: 0.5,
                               "\(mode.rawValue) visible clip width must equal full card width when not scrolling")
            }
        }

        // Direct measurement of PersistentScrollView's laid-out child width: when overflowing under
        // a legacy scroller, the child width matches `scroll.contentView.bounds.width` (~321 pt, not
        // 336 pt) so right-edge controls never clip behind the 15 pt scrollbar track.
        var measuredChildWidth: CGFloat = 0
        let probe = PersistentScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 900)
            }
            .frame(maxWidth: .infinity)
            .reportsWidth { measuredChildWidth = $0 }
        }
        .frame(width: MapOverlayLayout.cardWidth, height: 240)
        let probeRoot = await host(probe, size: CGSize(width: MapOverlayLayout.cardWidth, height: 240))
        let probeScroll = try XCTUnwrap(overflowingScrollViews(in: probeRoot).first, "harness: probe overflows")
        XCTAssertFalse(probeScroll.autohidesScrollers)
        XCTAssertEqual(probeScroll.scrollerStyle, .legacy)
        XCTAssertLessThan(probeScroll.contentView.bounds.width, MapOverlayLayout.cardWidth - 10)
        XCTAssertEqual(measuredChildWidth, probeScroll.contentView.bounds.width, accuracy: 1.0,
                       "PersistentScrollView child must lay out inside visible clip width, never clipping behind the legacy scrollbar")

        // Overflowing Settings panel keeps the legacy scroller AND its trailing AppKit controls stay
        // strictly inside `scroll.contentView.bounds.width`.
        let settingsState = makeState(mode: .teleport, stopCount: 0)
        let settingsSheet = OrganicSettingsSheet(isPresented: .constant(true))
            .environmentObject(settingsState)
            .environmentObject(TunneldManager.shared)
        let settingsRoot = await host(settingsSheet, size: CGSize(width: WindowLayout.minimumContentSize.width,
                                                                  height: WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight))
        assertOverflowingControlsFitInsideClipView(in: settingsRoot, "Settings panel")
    }

    private func assertOverflowingControlsFitInsideClipView(in root: NSView, _ what: String,
                                                            file: StaticString = #filePath, line: UInt = #line) {
        let overflowing = overflowingScrollViews(in: root)
        XCTAssertFalse(overflowing.isEmpty, "harness: \(what) overflows", file: file, line: line)
        for scroll in overflowing {
            XCTAssertFalse(scroll.autohidesScrollers, "\(what): legacy scroller visible", file: file, line: line)
            XCTAssertEqual(scroll.scrollerStyle, .legacy, "\(what): legacy scroller style", file: file, line: line)
            let visibleWidth = scroll.contentView.bounds.width
            XCTAssertLessThan(visibleWidth, scroll.bounds.width - 10, "\(what): scroller takes trailing track", file: file, line: line)
            let controls = descendantControls(in: scroll.documentView)
            XCTAssertFalse(controls.isEmpty, "harness: \(what) has controls inside scroll view", file: file, line: line)
            for control in controls {
                let rectInClip = control.convert(control.bounds, to: scroll.contentView)
                XCTAssertLessThanOrEqual(rectInClip.maxX, visibleWidth + 0.5,
                                         "\(what): control \(type(of: control)) maxX \(rectInClip.maxX) clips past visible width \(visibleWidth)",
                                         file: file, line: line)
            }
        }
    }

    private func descendantControls(in view: NSView?) -> [NSView] {
        guard let view else { return [] }
        var found: [NSView] = []
        if view is NSControl { found.append(view) }
        for subview in view.subviews { found += descendantControls(in: subview) }
        return found
    }

    func testJoystickSmoothCornersUsesSwitchToggleStyle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ModeContextCard.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func toggleLine("))
        let end = try XCTUnwrap(source.range(of: "private var metricsBlock:", range: start.upperBound..<source.endIndex))
        let body = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains(".toggleStyle(.switch)"),
                      "Joystick Smooth corners toggle must use .toggleStyle(.switch) like Settings and Map Modes")
    }

    private func allScrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for subview in view.subviews { found += allScrollViews(in: subview) }
        return found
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

    func testExpandedCollapsedSearchFitsCleanlyAtMinimumWindow() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures mounted ContentView at 800x560.")
        let state = makeState(mode: .teleport, stopCount: 0)
        MapOverlayFrames.frames = [:]; MapOverlayFrames.settled = [:]; MapOverlayFrames.locationRow = nil
        let size = WindowLayout.minimumContentSize
        let content = ContentView(initialState: ContentViewInitialState(mode: .teleport, cardOpen: false))
            .environmentObject(state).environmentObject(TunneldManager.shared).environment(\.colorScheme, .dark)
        let root = await host(content, size: size, titled: true)
        let window = try XCTUnwrap(root.window)
        await TestAppWindow.settle(window, root, size: size) {
            MapOverlayFrames.locationRow?.plan.searchCollapsed == true && MapOverlayFrames.settled["locationBar.search"] != nil
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.plan.searchCollapsed, true, "harness: 800x560 starts collapsed")
        XCTAssertEqual(try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"]?.width), LocationPanelMetrics.collapsedSearchWidth, accuracy: 1.0)
        // Verify mounted ContentView actually renders compactIconModes narrower than normal icon-only modes
        // and that its measured width clears both section gaps even under a tight 470 pt status bar at 800 px.
        let measured = try XCTUnwrap(MapOverlayFrames.locationRow?.widths)
        XCTAssertGreaterThan(measured.modesCompactIconOnly, 0)
        XCTAssertLessThan(measured.modesCompactIconOnly, measured.modesIconOnly - 20)
        let tightPlan = LocationRowPlan.make(rowWidth: size.width - 32,
                                             widths: LocationRowPlan.Widths(modesLabelled: measured.modesLabelled,
                                                                            modesIconOnly: measured.modesIconOnly,
                                                                            modesCompactIconOnly: measured.modesCompactIconOnly,
                                                                            status: [680, 660, 620, 550, 470]),
                                             searchFocused: false)
        XCTAssertTrue(tightPlan.compactIconModes)
        let compactMinX = (size.width - 32 - measured.modesCompactIconOnly) / 2 + tightPlan.modesOffset
        XCTAssertGreaterThanOrEqual(compactMinX - tightPlan.searchWidth, LocationPanelMetrics.sectionGap - 0.5)
        XCTAssertGreaterThanOrEqual((size.width - 32 - 470) - (compactMinX + measured.modesCompactIconOnly), LocationPanelMetrics.sectionGap - 0.5)
        state.requestLocationSearchFocus()
        await TestAppWindow.settle(window, root, size: size) {
            MapOverlayFrames.locationRow?.searchFocused == true
                && (MapOverlayFrames.settled["locationBar.search"]?.width ?? 0) > LocationPanelMetrics.collapsedSearchWidth + 150
        }
        XCTAssertEqual(MapOverlayFrames.locationRow?.plan.searchCollapsed, true)
        XCTAssertEqual(MapOverlayFrames.locationRow?.searchFocused, true)
        let search = try XCTUnwrap(MapOverlayFrames.settled["locationBar.search"])
        let modes = try XCTUnwrap(MapOverlayFrames.settled["locationBar.modes"])
        let status = try XCTUnwrap(MapOverlayFrames.settled["locationBar.status"])
        XCTAssertGreaterThan(search.width, LocationPanelMetrics.collapsedSearchWidth + 150)
        XCTAssertGreaterThanOrEqual(search.minY, modes.maxY + 4,
                                    "expanded search \(search) must drop below the 5 modes \(modes) instead of covering them")
        XCTAssertFalse(search.intersects(modes), "expanded search \(search) must never overlap modes \(modes)")
        XCTAssertFalse(search.intersects(status), "expanded search \(search) must never overlap status \(status)")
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
        XCTAssertEqual(window.frameAutosaveName, "", "the test host neither saves nor restores a window frame (WIN-1)")
        for size in [WindowLayout.minimumContentSize, CGSize(width: 1800, height: 1100)] {
            window.setContentSize(size)
            await TestAppWindow.settle(window, root, size: size) {
                ["titleBar", "titleBar.centre", "titleBar.trailing"].allSatisfy { MapOverlayFrames.frames[$0] != nil }
            }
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

    /// CI-4 (CircleCI job 81fcb262 on 65db6dd): the recorded frames are one store for every window. A closed
    /// window's late onDisappear removes the keys after this window recorded them; at an unchanged size
    /// nothing records them again, so the title-bar test found no row at 800x560 although the row was drawn.
    /// The bounded settle lays the window out afresh until its frames are back.
    func testTheTitleBarFramesComeBackAfterAnotherWindowRemovesThem() async throws {
        let state = makeState(mode: .teleport, stopCount: 0)
        MapOverlayFrames.frames = [:]
        let content = ContentView(initialState: ContentViewInitialState(mode: .teleport, cardOpen: false))
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
        let size = WindowLayout.minimumContentSize
        let root = await host(content, size: size, titled: true)
        let window = try XCTUnwrap(root.window)
        let keys = ["titleBar", "titleBar.centre", "titleBar.trailing"]
        let ready = { keys.allSatisfy { MapOverlayFrames.frames[$0] != nil } }
        await TestAppWindow.settle(window, root, size: size, until: ready)
        let measured = keys.map { MapOverlayFrames.frames[$0] }
        XCTAssertTrue(ready(), "harness: the row is measured first; recorded \(MapOverlayFrames.frames.keys.sorted())")
        // What another window's late onDisappear does to the shared store.
        keys.forEach { MapOverlayFrames.frames[$0] = nil }
        await TestAppWindow.settle(window, root, size: size, until: ready)
        XCTAssertTrue(ready(), "the row's frames are recorded again; recorded \(MapOverlayFrames.frames.keys.sorted())")
        XCTAssertEqual(keys.map { MapOverlayFrames.frames[$0] }, measured, "the frames are measured at the window's own size")
        XCTAssertEqual(window.contentLayoutRect.size.width, size.width, accuracy: 0.5, "the window keeps its size")
    }

    /// PR 9 review (BL-009): the bounded settle runs on the main actor, so `ready` and its AppKit layout run on the
    /// main thread after every `await`, and it reports whether `ready` held before its bound passed.
    func testTheBoundedSettleStaysOnTheMainThreadAndReportsWhetherReadyHeld() async throws {
        let size = CGSize(width: 320, height: 200)
        let window = TestAppWindow.make(size: size)
        // tearDown closes it and the test keeps its own reference, as `host` does.
        window.isReleasedWhenClosed = false
        let view = NSView(frame: CGRect(origin: .zero, size: size))
        window.contentView = view
        windows.append(window)
        var calls = 0, offMain = 0
        let held = await TestAppWindow.settle(window, view, size: size, within: 2) {
            calls += 1
            if !Thread.isMainThread { offMain += 1 }
            return calls >= 4
        }
        XCTAssertTrue(held, "ready held before the bound passed")
        XCTAssertEqual(offMain, 0, "ready ran off the main thread \(offMain) of \(calls) times")
        let start = ProcessInfo.processInfo.systemUptime
        let timedOut = await TestAppWindow.settle(window, view, size: size, within: 0.5) { false }
        XCTAssertFalse(timedOut, "a bound that passes without ready is reported")
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.5, "the bound is waited out")
    }

    /// PR 9 review round 2 (cubic 4977084630, CodeRabbit 4977111204): the result is the bounded loop's own. A `ready`
    /// that would hold only when asked again after the deadline is reported as not held, and it is not asked again:
    /// `measureGrid` counts steady passes inside `ready`, so a call after the bound would add one.
    func testTheBoundedSettleReportsTheLoopsResultAndDoesNotAskAgainAfterTheDeadline() async throws {
        let size = CGSize(width: 320, height: 200)
        let window = TestAppWindow.make(size: size)
        window.isReleasedWhenClosed = false
        let view = NSView(frame: CGRect(origin: .zero, size: size))
        window.contentView = view
        windows.append(window)
        // The clock reads the start twice (deadline, first relayout), then reads past the deadline.
        let base = Date()
        var clockReads = 0, pastDeadline = false, callsAfterDeadline = 0
        let clock: () -> Date = {
            clockReads += 1
            guard clockReads > 2 else { return base }
            pastDeadline = true
            return base.addingTimeInterval(10)
        }
        let held = await TestAppWindow.settle(window, view, size: size, within: 1, now: clock) {
            if pastDeadline { callsAfterDeadline += 1 }
            return pastDeadline
        }
        XCTAssertFalse(held, "ready held only after the bound passed, so the bound is reported")
        XCTAssertEqual(callsAfterDeadline, 0, "ready is not asked again once the bound passed")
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

    /// Settles, then keeps laying out until `ready` holds or `seconds` (3 by default) pass: a slower host (CircleCI run efe2506d
    /// on 24e4239) can publish measured frames after the fixed settle above. The recorded frames are one
    /// store for every window, and a closed window's late onDisappear can remove keys this window recorded
    /// (CI-4, CircleCI job 81fcb262); at an unchanged size nothing records them again. So every 0.3 s
    /// without them the window is laid out one point wider and back: each frame is recorded afresh, and
    /// the last record is taken at `size` itself. It runs on the main actor, so `ready` and every AppKit call stay
    /// on the main thread after each `await`, and it returns whether `ready` held: a caller that needs it fails when
    /// the bound passes instead of measuring frames that never settled (PR 9 review, BL-009).
    @MainActor
    @discardableResult
    static func settle(_ window: NSWindow, _ view: NSView, size: CGSize, within seconds: TimeInterval = 3,
                       now: () -> Date = Date.init, until ready: () -> Bool) async -> Bool {
        await settle(window, view, size: size)
        let deadline = now().addingTimeInterval(seconds)
        var nextRelayout = now().addingTimeInterval(0.3)
        // The loop's own last check is the result: asking again after the deadline could
        // report a late success, and `measureGrid` counts steady passes inside `ready`.
        var held = ready()
        while !held, now() < deadline {
            if now() >= nextRelayout {
                for width in [size.width + 1, size.width] {
                    window.setContentSize(CGSize(width: width, height: size.height))
                    view.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    await Task.yield()
                }
                nextRelayout = now().addingTimeInterval(0.3)
            }
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
            held = ready()
        }
        return held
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
        let style = body(of: "func locationSection(", until: "\n    }\n", in: design) ?? ""
        for part in [".background(", ".overlay(", ".shadow(", ".recordsMapOverlayFrame("] where !style.contains(part) {
            problems.append("the bar style lacks \(part)")
        }
        // UX-3b: three sections in one row, each drawn with `locationSection`.
        for (start, key) in [("private var searchBarPanel: some View", "\"locationBar.search\""),
                             ("private func modeBarPanel(iconOnly: Bool) -> some View", "\"locationBar.modes\""),
                             ("private func statusBarPanel(", "\"locationBar.status\"")] {
            let text = body(of: start, until: "\n    }\n", in: content) ?? ""
            if !text.contains(".locationSection(") || !text.contains(key) { problems.append("\(start) is not drawn as its own section") }
        }
        let panel = body(of: "private var locationPanel: some View", until: "\n    }\n", in: content) ?? ""
        // WIN-2: one row at every width (the owner rejected WIN-1's second row).
        if !panel.contains("ZStack(") || !panel.contains("HStack(spacing: 0)") || panel.contains("VStack(") {
            problems.append("the sections are not one row (search and status in an HStack, the modes centred over it)")
        }
        let pill = body(of: "private func modePill(", until: "private var savedHistoryButton", in: content) ?? ""
        if pill.isEmpty || pill.contains("location.savedHistory") || pill.contains("savedHistoryButton") {
            problems.append("Saved & History is still in the mode bar")
        }
        let modeBar = body(of: "private func modeBarPanel(iconOnly: Bool) -> some View", until: "\n    }\n", in: content) ?? ""
        if modeBar.isEmpty || modeBar.contains("savedHistoryButton") { problems.append("Saved & History is in the mode bar panel") }
        let status = body(of: "private func statusBarPanel(", until: "\n    }\n", in: content) ?? ""
        if !status.contains("savedHistoryButton") { problems.append("Saved & History is not in the status bar") }
        let saved = body(of: "private var savedHistoryButton: some View", until: "private var handleButton", in: content) ?? ""
        for part in ["savedOpen.toggle()", ".help(NSLocalizedString(\"location.savedHistory\"",
                     ".accessibilityLabel(NSLocalizedString(\"location.savedHistory\""] where !saved.contains(part) {
            problems.append("savedHistoryButton lacks \(part)")
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    func testExpandedCollapsedSearchDropsBelowModesAndNeverOverlaps() throws {
        let content = try source("PathChanger/UI/ContentView.swift")
        let chrome = body(of: "private var mapChrome: some View", until: "private var locationRowPlan", in: content) ?? ""
        let panel = body(of: "private var locationPanel: some View", until: "private var locationRowMeasurements", in: content) ?? ""
        let modeBar = body(of: "modeBarPanel(iconOnly: plan.modesIconOnly)", until: ".frame(maxWidth: .infinity)", in: panel) ?? ""
        XCTAssertFalse(modeBar.contains(".opacity(expanded"), "modeBarPanel must remain visible when Search opens below")
        XCTAssertFalse(modeBar.contains(".disabled(expanded") || modeBar.contains(".allowsHitTesting(!expanded"),
                       "modeBarPanel must remain interactive when Search opens below")
        XCTAssertFalse(panel.contains("LocationRowPlan.expandedSearchWidth("), "expanded Search must drop cleanly below locationPanel, never sit over modes")
        XCTAssertTrue(chrome.contains("if expanded {") && chrome.contains("searchBarPanel"), "expanded Search must render below locationPanel in mapChrome")
        let deliver = body(of: "private func deliverDeferredSearchFocus()", until: "private var searchBarPanel", in: content) ?? ""
        XCTAssertTrue(deliver.contains("guard searchFocusAttempt == attempt else { return }"), "stale deferred focus must abort after close")
    }
}

// MARK: - UX-3b one row: Search | Modes | Status (ux-batch addendum-1, replaces D-UX4)
// Moved from StopPanelLayoutTests.swift so that file stays under its size limit.

/// The frames one UX-3b row check needs: search, modes, status, mode group and Saved & History, the card
/// under the row, the map and its zoom buttons.
private struct RowMeasurement {
    let frames: [CGRect]
    let card: CGRect
    let cardKey: String
    let map: CGRect
    let zoom: CGRect?
    let atMinimum: Bool
    let searchFocused: Bool
}

extension GUIArrangementSnapshotTests {
    /// UX-3b: one 56 pt row of three separate sections at the top of the map: search at the leading
    /// edge, the five modes centred on the window's centre line, status (ending with Saved & History) at
    /// the trailing edge. The mode and Saved cards start one gap under the row (before, UX-3: three
    /// stacked full-width bars, 174 pt).
    func testTheLocationPanelIsOneRowOfThreeSections() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let keys = ["locationBar.search", "locationBar.modes", "locationBar.status", "modeGroup", "savedHistoryButton"]
        var problems: [String] = []
        if LocationPanelMetrics.height != 56 { problems.append("panel height \(LocationPanelMetrics.height), not 56") }
        for size in Self.overlayWindowSizes {
            let cases = [("card", "modeCard", ContentViewInitialState(mode: .jump, cardOpen: true)),
                         ("saved", "savedCard", ContentViewInitialState(mode: .teleport, savedOpen: true))]
            for (name, cardKey, initial) in cases {
                let measured = await measureOverlays(makeState(mode: initial.mode, stops: [stops[0]]), initial,
                                                     size: size, name: "row-\(name)-\(label(size))")
                let place = "(\(name), \(label(size)))"
                let frames = keys.compactMap { measured.overlays[$0] }
                guard frames.count == keys.count, let card = measured.overlays[cardKey], !measured.map.isNull else {
                    problems.append("not measured \(place): \((keys + [cardKey]).filter { measured.overlays[$0] == nil })")
                    continue
                }
                guard let record = MapOverlayFrames.locationRow else { problems.append("no row record \(place)"); continue }
                var found = rowProblems(RowMeasurement(frames: frames, card: card, cardKey: cardKey, map: measured.map,
                                                       zoom: measured.overlays["zoomStack"], atMinimum: size == WindowLayout.oneRowDesignSize,
                                                       searchFocused: record.searchFocused), at: place)
                if record.plan != LocationRowPlan.make(rowWidth: record.rowWidth, widths: record.widths, searchFocused: record.searchFocused) {
                    found.append("the row \(record.plan) is not the plan of its measured widths \(place)")
                }
                if !near(frames[0].width, record.plan.searchWidth) { found.append("search is \(frames[0].width) pt, the plan says \(record.plan.searchWidth) \(place)") }
                problems += found.isEmpty ? [] : found + ["  row record \(place): \(record)"]
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// The UX-3b checks for one window: one row, 56 pt sections, separate and ordered, modes centred on the
    /// window, budgets at the minimum window, Saved in the status section, the card under the row.
    private func rowProblems(_ row: RowMeasurement, at place: String) -> [String] {
        sectionProblems(row, at: place) + placementProblems(row, at: place)
    }

    /// One row of 56 pt sections inside the map, separate, at their edges, the modes centred on the window.
    private func sectionProblems(_ row: RowMeasurement, at place: String) -> [String] {
        let near = { (first: CGFloat, second: CGFloat, tolerance: CGFloat) in abs(first - second) <= tolerance }
        var found: [String] = []
        let (search, modes, status, group, map) = (row.frames[0], row.frames[1], row.frames[2], row.frames[3], row.map)
        for (name, frame) in [("search", search), ("modes", modes), ("status", status)] {
            if !near(frame.height, LocationPanelMetrics.height, 0.5) { found.append("\(name) section is \(frame.height) pt tall \(place)") }
            if !near(frame.minY, search.minY, 0.5) { found.append("\(name) section \(frame) is not in one row with search \(search) \(place)") }
            if !map.insetBy(dx: -0.5, dy: -0.5).contains(frame) { found.append("\(name) section \(frame) is clipped by the map \(map) \(place)") }
        }
        if modes.minX - search.maxX < 7.5 || status.minX - modes.maxX < 7.5 {
            found.append("sections overlap or are under 8 pt apart: search \(search), modes \(modes), status \(status) \(place)")
        }
        if !near(search.minX, map.minX + Organic.space4, 1) { found.append("search \(search) is not at the leading edge of \(map) \(place)") }
        if !near(status.maxX, map.maxX - Organic.space4, 1) { found.append("status \(status) is not at the trailing edge of \(map) \(place)") }
        // When the modes cannot sit at dead-center:
        // - collapsed Search: centered symmetrically between Search and Status (`leftGap == rightGap`)
        // - open Search: shifted by the minimum needed to clear Status or Search (`sectionGap` on the tight side).
        let centred = near(modes.midX, map.midX, 1) && near(group.midX, map.midX, 1)
        let leftGap = modes.minX - search.maxX
        let rightGap = status.minX - modes.maxX
        let minGap = LocationPanelMetrics.sectionGap - 1.5
        let isCollapsedSearch = near(search.width, LocationPanelMetrics.collapsedSearchWidth, 1)
        let balanced = isCollapsedSearch
            ? (near(leftGap, rightGap, 1.5) && leftGap >= minGap)
            : ((near(rightGap, LocationPanelMetrics.sectionGap, 1.5) && leftGap >= minGap)
               || (near(leftGap, LocationPanelMetrics.sectionGap, 1.5) && rightGap >= minGap))
        if !centred, !balanced {
            found.append("the modes \(modes) are neither centred at \(map.midX) nor minimally offset (gaps \(leftGap) vs \(rightGap)) \(place)")
        }
        return found
    }

    /// Budgets at the minimum window, Saved in the status section, the card under the row, the zoom buttons clear.
    private func placementProblems(_ row: RowMeasurement, at place: String) -> [String] {
        var found: [String] = []
        let (search, modes, status, saved, card) = (row.frames[0], row.frames[1], row.frames[2], row.frames[4], row.card)
        if row.atMinimum {
            // A focused search field takes its whole side (LocationRowPlan); the 300 pt budget is for the field at rest.
            // The labelled mode group is 460 pt plus 2 * LocationPanelMetrics.inset (12 pt) for its section frame.
            let budgets = [("search", search, CGFloat(300)),
                           ("modes", modes, 460 + 2 * LocationPanelMetrics.inset),
                           ("status", status, 420)].filter { !row.searchFocused || $0.0 != "search" }
            // The sections hold text, so their ideal widths follow the host's font metrics: CircleCI's macOS
            // renders every status form 1-1.5 pt wider than this Mac (compact 421 vs 419.5; CI-3). The fit checks
            // above stay exact.
            let textMetricsTolerance: CGFloat = 2
            for (name, frame, budget) in budgets where frame.width > budget + textMetricsTolerance {
                found.append("\(name) section is \(frame.width) pt wide, over its \(budget) pt budget \(place)")
            }
        }
        if !status.contains(saved) { found.append("Saved & History \(saved) is not in the status section \(status) \(place)") }
        let rowBottom = max(search.maxY, status.maxY)
        if card.minY < rowBottom || card.minY > rowBottom + Organic.space3 + 1 {
            found.append("\(row.cardKey) \(card) does not start one gap under the panel (bottom \(rowBottom)) \(place)")
        }
        if let zoom = row.zoom, [search, modes, status].contains(where: { overlap($0, zoom) }) {
            found.append("a section covers the zoom buttons \(zoom) \(place)")
        }
        return found
    }

    /// UX-3b owner options 2 + 1 + 4 (2026-12-05): with a long applied coordinate and a long place name the row
    /// passes every one-row check at the minimum window and at 1800 pt, the modes stay centred, the row follows
    /// `LocationRowPlan` of its measured widths, nothing is compacted at 1800, and the full coordinate is in the
    /// map footer. Records the window width from which the modes keep their labels (option 4).
    func testALongPlaceNameAndCoordinateStillFitTheOneRow() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let far = LocationCoordinate(latitude: -33.868820, longitude: -151.209296)
        let street = PlaceDescription(subThoroughfare: "1909", thoroughfare: "Avenida Presidente Juscelino Kubitschek de Oliveira",
                                      locality: "São Bernardo do Campo")
        let keys = ["locationBar.search", "locationBar.modes", "locationBar.status", "modeGroup", "savedHistoryButton"]
        var problems: [String] = []
        for size in Self.overlayWindowSizes {
            let geocoder = FakeReverseGeocoder()
            await geocoder.setResult(.success(street), near: far)
            let resolver = PlaceNameResolver(geocoder: geocoder, minimumInterval: 0)
            resolver.update(for: far)
            await resolver.pendingLookup?.value
            XCTAssertEqual(resolver.placeName, PlaceNameFormatter.name(for: street), "harness: the place name is known")
            let state = makeState(mode: .teleport, placeNameResolver: resolver)
            await hold(far, on: state, thenMode: .teleport)
            let measured = await measureOverlays(state, ContentViewInitialState(mode: .teleport, cardOpen: true),
                                                 size: size, name: "row-long-\(label(size))")
            let place = "(long name and coordinate, \(label(size)))"
            let frames = keys.compactMap { measured.overlays[$0] }
            guard frames.count == keys.count, let card = measured.overlays["modeCard"], !measured.map.isNull,
                  let record = MapOverlayFrames.locationRow else {
                problems.append("not measured \(place): \(keys.filter { measured.overlays[$0] == nil })")
                continue
            }
            var found = rowProblems(RowMeasurement(frames: frames, card: card, cardKey: "modeCard", map: measured.map,
                                                   zoom: measured.overlays["zoomStack"], atMinimum: size == WindowLayout.oneRowDesignSize,
                                                   searchFocused: record.searchFocused), at: place)
            let applied = measured.overlays["status.location.status.coordinate"] ?? .null
            let appliedMost = LocationPanelMetrics.appliedValueMaxWidth + 7 + 6 + 2 * LocationPanelMetrics.statusCellPadding + 0.5
            if applied.isNull || applied.width > appliedMost { found.append("the Applied cell \(applied) is not cut short to \(appliedMost) pt \(place)") }
            if let width = measured.overlays["locationStatus.\(record.plan.status)"]?.width,
               !near(width, record.widths.status[record.plan.status.rawValue]) {
                found.append("the shown status is \(width) pt, its measured form \(record.widths.status[record.plan.status.rawValue]) \(place)")
            }
            let cells = measured.overlays.filter { $0.key.hasPrefix("status.") || $0.key.hasPrefix("locationStatus.") }
                .sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            problems += found.isEmpty ? [] : found + ["  row record \(place): \(record)", "  cells: \(cells)"]
            if record.plan != LocationRowPlan.make(rowWidth: record.rowWidth, widths: record.widths, searchFocused: record.searchFocused) {
                problems.append("the row \(record.plan) is not the plan of its measured widths \(record) \(place)")
            }
            // Wider than the minimum the row keeps labelled modes, the place name and the full connection text
            // (owner decision 2026-12-07); with this worst-case name only the cell titles may go.
            // WIN-1: checked where it always was, the 1800 pt window; narrower windows may compact.
            if size == CGSize(width: 1800, height: 1100),
               record.plan.status.rawValue > LocationRowPlan.StatusForm.iconActions.rawValue || record.plan.modesIconOnly {
                problems.append("the row is compacted at \(label(size)): \(record.plan)")
            }
            if measured.overlays["mapFooterCoordinate"] == nil { problems.append("the map footer shows no coordinate \(place)") }
            // Option 4: the modes keep their labels while one side holds both the search minimum and the most
            // compact status, so from this window width on (the row keeps `Organic.space4` on each side).
            let need = max(LocationPanelMetrics.searchMinWidth, record.widths.status[LocationRowPlan.StatusForm.connectionCompact.rawValue])
            let labelledFrom = record.widths.modesLabelled + 2 * (need + LocationPanelMetrics.sectionGap) + 2 * Organic.space4
            let fitsFrom = record.widths.modesIconOnly + 2 * (need + LocationPanelMetrics.sectionGap) + 2 * Organic.space4
            let fullTextFrom = { (form: LocationRowPlan.StatusForm) in
                record.widths.modesLabelled + 2 * (record.widths.status[form.rawValue] + LocationPanelMetrics.sectionGap) + 2 * Organic.space4
            }
            if size == WindowLayout.oneRowDesignSize {
                XCTContext.runActivity(named: "UX-3b option 4 thresholds (worst case: long name, transport unknown): fits from window \(fitsFrom), labelled modes from \(labelledFrom), name shown from \(fullTextFrom(.iconActions)), titled from \(fullTextFrom(.titled)); plan at 1180 \(record.plan.status) icon-only modes \(record.plan.modesIconOnly)") { _ in }
            }
            print("UX-3b row \(label(size)): plan \(record.plan) widths \(record.widths) labelled modes from window width \(labelledFrom) fits from \(fitsFrom)")
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// Owner decision (2026-12-06): the search field takes no focus when the window opens and keeps its 300 pt
    /// resting width. That a click then widens it to its whole side is covered by `LocationRowPlanTests` (the
    /// focused plan) and the ContentView source check; the rendered widening after a real click is an owner GUI
    /// check, because a click posted in the test host does not reach a settled focused layout (UX-3b, 2026-12-07).
    func testSearchTakesNoFocusAtLaunch() async {
        let state = makeState(mode: .teleport)
        let measured = await measureOverlays(state, ContentViewInitialState(mode: .teleport),
                                             size: WindowLayout.minimumContentSize, name: "search-focus")
        guard let atLaunch = MapOverlayFrames.locationRow, let search = measured.overlays["locationBar.search"] else {
            return XCTFail("not measured")
        }
        XCTAssertFalse(atLaunch.searchFocused, "the search field takes no focus when the window opens")
        // WIN-2: at the 800 pt minimum search is its collapsed magnifier (step 5/6), closed at launch.
        XCTAssertEqual(search.width, atLaunch.plan.searchCollapsed ? LocationPanelMetrics.collapsedSearchWidth
                                     : min(LocationPanelMetrics.searchBaseWidth, atLaunch.plan.side), accuracy: 0.5)
    }

    /// AUDIT-18 item 2: measured in the real app host with BOTH Reapply and Clear rendered,
    /// `.iconActions` must actually shrink below `.valuesOnly` (proving full text collapsed
    /// to icons), and narrower status forms must never expand back wider than `.iconActions`.
    func testNarrowerStatusFormsNeverExpandWiderThanIconActions() async throws {
        let state = makeState(mode: .teleport, stops: [stops[0]])
        state.locationSessionCoordinator.select(stops[0], mode: .teleport)
        let request = try state.locationSessionCoordinator.beginApplication()
        let receipt = LocationInjectionReceipt(
            requestID: request.id,
            session: UUID(),
            coordinate: stops[0],
            transport: .wifi,
            actualChannel: .networkLockdown,
            endpointClass: .direct,
            sessionGeneration: 1,
            completedAt: Date(),
            outcome: .applied
        )
        XCTAssertNil(state.locationSessionCoordinator.accept(receipt))
        state.locationSessionCoordinator.connectionLost(reason: "link lost")
        XCTAssertTrue(
            LocationReapplyAvailability.isOffered(
                connection: state.locationSessionCoordinator.state.connection,
                application: state.locationSessionCoordinator.state.application
            ),
            "precondition: Reapply must be offered so the test covers both Reapply and Clear"
        )

        _ = await measureOverlays(state, ContentViewInitialState(mode: .teleport),
                                  size: WindowLayout.minimumContentSize, name: "compact-status-monotonic")
        guard let row = MapOverlayFrames.locationRow else { return XCTFail("locationRow not measured") }
        let valuesOnlyWidth = row.widths.width(of: .valuesOnly)
        let iconWidth = row.widths.width(of: .iconActions)
        let appliedShortWidth = row.widths.width(of: .appliedShort)
        let compactWidth = row.widths.width(of: .connectionCompact)
        XCTAssertGreaterThan(valuesOnlyWidth, 0)
        XCTAssertGreaterThan(iconWidth, 0)
        XCTAssertGreaterThan(appliedShortWidth, 0)
        XCTAssertGreaterThan(compactWidth, 0)
        XCTAssertLessThan(iconWidth, valuesOnlyWidth - 20,
                          ".iconActions (\(iconWidth) pt) must be meaningfully narrower than full-text .valuesOnly (\(valuesOnlyWidth) pt)")
        XCTAssertLessThanOrEqual(appliedShortWidth, iconWidth + 0.5,
                                 ".appliedShort (\(appliedShortWidth) pt) must not widen past .iconActions (\(iconWidth) pt)")
        XCTAssertLessThanOrEqual(compactWidth, appliedShortWidth + 0.5,
                                 ".connectionCompact (\(compactWidth) pt) must not widen past .appliedShort (\(appliedShortWidth) pt)")
    }

    /// UX-3 (owner option A, 2026-12-04): at the minimum window every mode card, a running Jump card and the
    /// Saved card start below the bars and end one inset above the map bottom; Move and Reset stay reachable.
    func testEveryCardFitsUnderTheBarsAtTheMinimumWindow() async {
        struct FitCase { let name: String; let state: AppState; let initial: ContentViewInitialState; let key: String }
        var cases: [FitCase] = [AppMode.teleport, .twospot, .route, .joystick].map { mode in
            FitCase(name: mode.rawValue, state: makeState(mode: mode, stops: [.teleport, .joystick].contains(mode) ? [stops[0]] : [stops[0], stops[1], stops[2]]),
                    initial: ContentViewInitialState(mode: mode, cardOpen: true), key: "modeCard")
        }
        let jump = makeState(mode: .jump, stops: [stops[0], stops[1], stops[2]], settings: settings(.jump) { $0.jumpTiming = .realistic })
        await jump.startSimulation()
        await start(jump) { jump.stopProgress?.phase == .waitingToJump }
        cases += [FitCase(name: "Jump running", state: jump, initial: ContentViewInitialState(mode: .jump, cardOpen: true), key: "modeCard"),
                  FitCase(name: "Saved", state: makeState(mode: .teleport), initial: ContentViewInitialState(mode: .teleport, savedOpen: true), key: "savedCard")]
        var problems: [String] = []
        // WIN-1: at every tested window size, from the 960 x 640 minimum to full screen.
        for size in Self.overlayWindowSizes { for fit in cases {
            let (name, key) = (fit.name + " " + label(size), fit.key)
            let measured = await measureOverlays(fit.state, fit.initial, size: size, name: "fit-\(name)")
            let bars = ["locationBar.search", "locationBar.modes", "locationBar.status"].compactMap { measured.overlays[$0] }
            guard let card = measured.overlays[key], bars.count == 3, !measured.map.isNull else {
                problems.append("\(name): card, bars or map not measured"); continue
            }
            if card.minY < bars[2].maxY || bars.contains(where: { overlap($0, card) }) { problems.append("\(name): \(card) overlaps the bars \(bars)") }
            if card.maxY > measured.map.maxY - MapOverlayLayout.inset + 0.5 { problems.append("\(name): \(card) ends below the map area \(measured.map)") }
            if key == "modeCard" {
                let footer = measured.overlays["cardFooter"] ?? .null
                if !card.insetBy(dx: -0.5, dy: -0.5).contains(footer) || footer.height < 20 {
                    problems.append("\(name): Move and Reset not reachable, footer \(footer) in card \(card)")
                }
            }
        } }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
