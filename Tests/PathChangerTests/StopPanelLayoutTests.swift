//
//  StopPanelLayoutTests.swift
//  PathChangerTests
//
//  The mounted mode card laid out the way ContentView places it, in an offscreen
//  window at fixed sizes: its footer (Move/Stop, Pause/Resume, Reset Route) must stay
//  inside the area the window gives the card, and content that does not fit scrolls.
//  GUI automation is blocked in agent sessions, so this is the hosted substitute.
//
//  PNG snapshots are written only when the marker file
//  `docs/superpowers/specs/stop-panel-snapshots/tmp_rovodev_write_snapshots` exists, so
//  ordinary test runs never touch the worktree.
//

import XCTest
import SwiftUI
import AppKit
@testable import PathChanger

/// Acknowledges every application at once.
private actor PanelAckInjector: LocationInjecting {
    func apply(_ request: LocationApplicationRequest) async throws -> LocationInjectionReceipt {
        LocationInjectionReceipt(
            requestID: request.id,
            session: UUID(),
            coordinate: request.coordinate,
            transport: request.target.transport,
            actualChannel: request.target.transport == .usb ? .usbLockdown : .networkLockdown,
            endpointClass: .direct,
            sessionGeneration: request.sessionGeneration ?? 1,
            completedAt: Date(),
            outcome: .applied
        )
    }

    func clear(target: LocationInjectionTarget, session: LocationSessionIdentity?) async throws {}
    func events() async -> AsyncStream<LocationBridgeEvent> { AsyncStream { _ in } }
}

/// Holds every route delay (a countdown tick) until released, so a run stays mid-wait.
@MainActor
private final class DelayGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var held = true

    func wait() async {
        guard held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseAll() {
        held = false
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

@MainActor
private final class PanelFrameRecorder {
    var cardFrame: CGRect = .zero
}

/// The map area as ContentView lays it out: the card at the top leading corner with the
/// same insets, over a stand-in for the map.
private struct PanelHost: View {
    let appState: AppState
    let mode: AppMode
    let insets: EdgeInsets
    let recorder: PanelFrameRecorder

    var body: some View {
        ZStack(alignment: .topLeading) {
            Organic.neutral300
            ModeContextCard(
                mode: .constant(mode),
                latitudeInput: .constant(""),
                longitudeInput: .constant(""),
                address: "Tap the map",
                onClose: {},
                onMove: {},
                onCommitCoords: {}
            )
            .background(
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named("panelHost"))
                    Color.clear
                        .onAppear { recorder.cardFrame = frame }
                        .onChange(of: frame) { _, newFrame in recorder.cardFrame = newFrame }
                }
            )
            .padding(insets)
        }
        .coordinateSpace(name: "panelHost")
        .environmentObject(appState)
        .environmentObject(TunneldManager.shared)
        .environment(\.colorScheme, .dark)
    }
}

@MainActor
final class StopPanelLayoutTests: XCTestCase {
    /// "before" for snapshots of the unmodified card, "after" once the fix lands.
    private static let snapshotPhase = "after"
    /// ContentView's placement of the card in the map area.
    private static let insets = ModeContextCard.placementInsets
    /// The map area of the smallest window (760 pt minus the title-bar row), a smaller
    /// one, and a tall one.
    private static let minimumMapHeight = WindowLayout.minimumContentSize.height - WindowChrome.titleBarHeight
    private static let smallMapHeight: CGFloat = 506
    private static let tallMapHeight: CGFloat = 986
    private static let mapWidth: CGFloat = 368

    // About 100 m apart: north, then east.
    private let s0 = LocationCoordinate(latitude: 35.68000, longitude: 139.76000)
    private let s1 = LocationCoordinate(latitude: 35.68090, longitude: 139.76000)
    private let s2 = LocationCoordinate(latitude: 35.68090, longitude: 139.76110)

    private var gates: [DelayGate] = []
    private var runs: [Task<Void, Never>] = []
    private var states: [AppState] = []
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for state in states { await state.stopSimulation() }
        gates.forEach { $0.releaseAll() }
        for run in runs { await run.value }
        windows.forEach { $0.close() }
        gates = []; runs = []; states = []; windows = []
        try await super.tearDown()
    }

    // MARK: Harness

    private func makeState(mode: AppMode, stops: [LocationCoordinate], settings: StopTravelSettings?) -> AppState {
        let gate = DelayGate()
        gates.append(gate)
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: PanelAckInjector(),
            routeDelay: { _ in await gate.wait() }
        )
        states.append(state)
        state.selectedDevice = Device(id: "panel-device", displayName: "Panel Device", connectionType: .wifi)
        state.isTunneldRunning = true
        state.activeMode = mode
        state.autoSpeed = true
        state.setSpeed(.walking)
        for stop in stops { state.stageLocation(stop, for: mode) }
        if let settings { state.setStopTravelSettings(settings, for: mode) }
        state.locationSessionCoordinator.connectionReady(
            LocationSessionIdentity(stableDeviceID: "panel-device", transport: .wifi, endpointClass: .unresolved, generation: 1)
        )
        return state
    }

    private var realisticJump: StopTravelSettings {
        var settings = StopTravelSettings.defaults(for: .jump)
        settings.jumpTiming = .realistic
        return settings
    }

    /// Jump, Realistic, one stop per Move: stop 1 placed, then a Move waiting the trip
    /// time before jumping to stop 2 (screenshot A).
    private func makeActiveJump(paused: Bool = false) async -> AppState {
        let state = makeState(mode: .jump, stops: [s0, s1, s2], settings: realisticJump)
        await state.startSimulation()
        XCTAssertEqual(state.jumpIndex, 1, "harness: stop 1 placed")
        let run = Task { await state.startSimulation() }
        runs.append(run)
        await waitUntil { state.stopProgress != nil }
        if paused {
            state.pauseMovement()
            await waitUntil { state.stopProgress?.isPaused == true }
        }
        return state
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    private struct Layout {
        let view: NSView
        let card: CGRect
        let mapSize: CGSize
        /// The bottom edge the card must not pass.
        var availableBottom: CGFloat { mapSize.height - StopPanelLayoutTests.insets.bottom }
        var availableHeight: CGFloat { availableBottom - StopPanelLayoutTests.insets.top }
    }

    private func layOut(_ state: AppState, mode: AppMode, mapHeight: CGFloat) async -> Layout {
        let recorder = PanelFrameRecorder()
        let size = CGSize(width: Self.mapWidth, height: mapHeight)
        let hosting = NSHostingView(rootView: PanelHost(appState: state, mode: mode, insets: Self.insets, recorder: recorder))
        // The window decides the size, as the user-sized app window does; the content's
        // ideal size must not grow the host (it did, hiding the overflow).
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        // A plain fixed-size container stands in for the user-sized window: the host is
        // pinned to it, so the card's ideal height can never grow what is shown.
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        windows.append(window)
        window.setContentSize(size)
        container.frame = NSRect(origin: .zero, size: size)
        hosting.frame = container.bounds
        // Measured heights re-render; give layout a few passes to settle.
        for _ in 0..<6 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
        }
        XCTAssertEqual(hosting.bounds.size, size, "harness: the host keeps the window's size")
        return Layout(view: container, card: recorder.cardFrame, mapSize: size)
    }

    private func snapshot(_ layout: Layout, name: String) {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/superpowers/specs/stop-panel-snapshots")
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("tmp_rovodev_write_snapshots").path) else { return }
        let view = layout.view
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return XCTFail("no bitmap for \(name)")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return XCTFail("no PNG for \(name)") }
        let height = Int(layout.availableHeight.rounded())
        let file = directory.appendingPathComponent("\(Self.snapshotPhase)-\(name)-336x\(height).png")
        XCTAssertNoThrow(try png.write(to: file))
    }

    private func assertCardFits(_ layout: Layout, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(layout.card.height, 100, "harness: the card was measured (\(what))", file: file, line: line)
        XCTAssertLessThanOrEqual(
            layout.card.maxY, layout.availableBottom + 0.5,
            "\(what): the card (and its footer, its last element) must end inside the map area; " +
            "card \(layout.card), available bottom \(layout.availableBottom)",
            file: file, line: line
        )
    }

    // MARK: - Layout

    func testActiveJumpCardKeepsItsFooterInsideTheSmallestWindow() async {
        let state = await makeActiveJump()
        let layout = await layOut(state, mode: .jump, mapHeight: Self.minimumMapHeight)
        snapshot(layout, name: "jump-active")
        assertCardFits(layout, "Jump running, smallest window")
    }

    func testActiveJumpCardKeepsItsFooterInsideASmallerWindow() async {
        let state = await makeActiveJump()
        MapOverlayFrames.frames = [:]
        let layout = await layOut(state, mode: .jump, mapHeight: Self.smallMapHeight)
        snapshot(layout, name: "jump-active")
        // Below the minimum window the full inset is not guaranteed (owner, UX-3 option A, 2026-12-04):
        // the card stays inside the map edge, scrolls, and its footer (Move, Pause, Reset Route) stays on screen.
        XCTAssertLessThanOrEqual(layout.card.maxY, layout.mapSize.height + 0.5, "the card \(layout.card) ends inside the map edge")
        let footer = MapOverlayFrames.frames["cardFooter"] ?? .null
        XCTAssertTrue(layout.card.insetBy(dx: -0.5, dy: -0.5).contains(footer) && footer.height > 20 && footer.maxY <= layout.mapSize.height + 0.5,
                      "Move and Reset stay reachable: footer \(footer) inside the card \(layout.card) and the map")
    }

    func testPausedJumpCardKeepsItsFooterInside() async {
        let state = await makeActiveJump(paused: true)
        let layout = await layOut(state, mode: .jump, mapHeight: Self.minimumMapHeight)
        snapshot(layout, name: "jump-paused")
        assertCardFits(layout, "Jump paused")
    }

    func testExpandedJumpTimingCardKeepsItsFooterInside() async {
        let state = makeState(mode: .jump, stops: [s0, s1, s2], settings: realisticJump)
        for height in [Self.minimumMapHeight, Self.smallMapHeight] {
            let layout = await layOut(state, mode: .jump, mapHeight: height)
            snapshot(layout, name: "jump-expanded")
            assertCardFits(layout, "Jump timing shown, map height \(height)")
        }
    }

    func testIdleJumpAndTravelCardsKeepTheirFooterInside() async {
        let jump = makeState(mode: .jump, stops: [s0, s1, s2], settings: nil)
        let jumpLayout = await layOut(jump, mode: .jump, mapHeight: Self.minimumMapHeight)
        snapshot(jumpLayout, name: "jump-idle")
        assertCardFits(jumpLayout, "Jump idle")

        let travel = makeState(mode: .route, stops: [s0, s1, s2], settings: nil)
        for height in [Self.minimumMapHeight, Self.smallMapHeight] {
            let layout = await layOut(travel, mode: .route, mapHeight: height)
            snapshot(layout, name: "travel-idle")
            assertCardFits(layout, "Multi-Spot travel idle, map height \(height)")
        }
    }

    func testATallWindowShowsTheWholeRunningCardWithoutStretchingIt() async {
        let state = await makeActiveJump()
        let layout = await layOut(state, mode: .jump, mapHeight: Self.tallMapHeight)
        snapshot(layout, name: "jump-active")
        assertCardFits(layout, "Jump running, tall window")
    }

    func testRedesignedActiveStopRunFooterStaysCompactWithDetourNote() async {
        let state = await makeActiveJump()
        MapOverlayFrames.frames = [:]
        let layout = await layOut(state, mode: .jump, mapHeight: Self.minimumMapHeight)
        assertCardFits(layout, "Jump active compact footer")
        let footer = MapOverlayFrames.frames["cardFooter"] ?? .null
        XCTAssertGreaterThan(footer.height, 80, "harness: footer rendered with StopRunPanel + actions")
        XCTAssertLessThanOrEqual(
            footer.height, 175,
            "redesigned StopRunPanel + action row must stay compact (<= 175 pt); measured \(footer.height)"
        )

        // Measure StopRunPanel without vs with a detour note at card inner width (308 pt) to prove
        // the detour alert actually renders AND stays compact (<= 120 pt, down from ~210 pt).
        var baseProgress = StopProgress(
            nextStopIndex: 3, totalStops: 11, legSecondsLeft: 441, holdSecondsLeft: nil,
            heldStopIndex: 2, usesStraightLineFallback: false, fallbackNote: nil, isPaused: false, phase: .waitingToJump
        )
        baseProgress.phaseSecondsTotal = 600
        let summary = StopTravelCardText.compactPhaseSummary(baseProgress, settings: realisticJump, travelName: "Walking")
        let explanation = StopTravelCardText.phaseExplanation(baseProgress, settings: realisticJump, travelName: "Walking")
        let width = MapOverlayLayout.cardWidth - 2 * ModeContextCard.gutter
        let baseHosting = NSHostingView(rootView: StopRunPanel(progress: baseProgress, summary: summary, explanation: explanation).frame(width: width))
        baseHosting.layoutSubtreeIfNeeded()
        var detourProgress = baseProgress
        detourProgress.routeNote = MapKitRoadRouter.detourNote
        let detourHosting = NSHostingView(rootView: StopRunPanel(progress: detourProgress, summary: summary, explanation: explanation).frame(width: width))
        detourHosting.layoutSubtreeIfNeeded()
        let baseHeight = baseHosting.fittingSize.height
        let detourHeight = detourHosting.fittingSize.height
        XCTAssertGreaterThan(detourHeight, baseHeight + 8, "detour alert chip must render as a visible row (base=\(baseHeight), detour=\(detourHeight))")
        XCTAssertLessThanOrEqual(detourHeight, 120, "redesigned StopRunPanel with detour note must stay <= 120 pt; measured \(detourHeight)")
    }

    func testAShortCardHugsItsContentInsteadOfFillingTheWindow() async {
        let state = makeState(mode: .teleport, stops: [], settings: nil)
        let layout = await layOut(state, mode: .teleport, mapHeight: Self.minimumMapHeight)
        snapshot(layout, name: "teleport-idle")
        assertCardFits(layout, "Teleport idle")
        // A card that hugs its content is the same height in the smallest and a tall window
        // (owner, UX-3 option A, 2026-12-04); the old maxHeight regression stretched it.
        let tall = await layOut(state, mode: .teleport, mapHeight: Self.tallMapHeight)
        XCTAssertEqual(layout.card.height, tall.card.height, accuracy: 1, "a short card must not stretch to the window")
    }
}

// MARK: - GUI arrangement snapshots (2026-11-04)

/// The whole window and its sections in fixture states (no device, no tunnel), rendered
/// offscreen in light and dark. PNGs are written only when the marker
/// `docs/superpowers/specs/gui-arrangement-snapshots/tmp_rovodev_write_snapshots` exists;
/// ordinary runs only check that each state renders.
@MainActor
final class GUIArrangementSnapshotTests: XCTestCase {
    /// What MapKit drew in the last `measureOverlays` window, for harness failure messages.
    var lastMapKitInventory: [String] = []
    /// How long the last `measureOverlays` waited for MapKit's logo and Legal link, in seconds.
    var lastLegalWait: TimeInterval = 0

    /// "before" for the arrangement as it was, "after" once the redesign lands.
    static let snapshotPhase = "after"
    static let windowSize = CGSize(width: 1280, height: 800)

    private let s0 = LocationCoordinate(latitude: 35.68000, longitude: 139.76000)
    /// The first stop, for the checks kept in MapZoomTests.swift.
    var firstStop: LocationCoordinate { s0 }
    private let s1 = LocationCoordinate(latitude: 35.68090, longitude: 139.76000)
    private let s2 = LocationCoordinate(latitude: 35.68090, longitude: 139.76110)
    /// The three stops for the tests in ScrollCueLayoutTests.swift.
    var stops: [LocationCoordinate] { [s0, s1, s2] }
    /// About 200 m north of `s0`: a Realistic jump at walking speed waits about 2:20.
    let far = LocationCoordinate(latitude: 35.68180, longitude: 139.76000)

    private var gates: [DelayGate] = []
    private var runs: [Task<Void, Never>] = []
    private var states: [AppState] = []
    private var windows: [NSWindow] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for state in states { await state.stopSimulation() }
        gates.forEach { $0.releaseAll() }
        for run in runs { await run.value }
        closeWindows()
        for suite in Set(suites) {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            // removePersistentDomain empties the domain but leaves its plist behind.
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        gates = []; runs = []; states = []; windows = []; suites = []
        try await super.tearDown()
    }

    // MARK: Fixtures

    static let wifiPhone = Device(
        id: "00008120-000A1B2C3D4E5F60", displayName: "Ada's iPhone", connectionType: .wifi,
        productType: "iPhone16,1", productVersion: "17.6", deviceName: "Ada's iPhone"
    )
    static let usbPhone = Device(
        id: "00008030-001122334455667A", displayName: "Test iPhone", connectionType: .usb,
        productType: "iPhone14,2", productVersion: "17.4", deviceName: "Test iPhone"
    )

    func makeState(mode: AppMode, stops: [LocationCoordinate] = [], settings: StopTravelSettings? = nil,
                   placeNameResolver: PlaceNameResolver? = nil) -> AppState {
        let gate = DelayGate()
        gates.append(gate)
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: PanelAckInjector(),
            placeNameResolver: placeNameResolver,
            routeDelay: { _ in await gate.wait() }
        )
        states.append(state)
        state.availableDevices = [Self.wifiPhone, Self.usbPhone]
        state.selectedDevice = Self.wifiPhone
        state.device.wifiDirectDeviceIds = [Self.wifiPhone.id]
        state.device.usbDirectDeviceIds = [Self.usbPhone.id]
        state.isTunneldRunning = true
        state.activeMode = mode
        state.autoSpeed = true
        state.setSpeed(.walking)
        for stop in stops { state.stageLocation(stop, for: mode) }
        if let settings { state.setStopTravelSettings(settings, for: mode) }
        state.locationSessionCoordinator.connectionReady(
            LocationSessionIdentity(stableDeviceID: Self.wifiPhone.id, transport: .wifi, endpointClass: .unresolved, generation: 1)
        )
        return state
    }

    /// Applies `coordinate` through Teleport (acknowledged at once), then switches to `mode`.
    func hold(_ coordinate: LocationCoordinate, on state: AppState, thenMode mode: AppMode) async {
        state.activeMode = .teleport
        state.stageLocation(coordinate, for: .teleport)
        await state.startSimulation()
        XCTAssertEqual(state.currentLocation, coordinate, "harness: the location is held")
        state.activeMode = mode
    }

    func start(_ state: AppState, until condition: @escaping () -> Bool) async {
        let run = Task { await state.startSimulation() }
        runs.append(run)
        await waitUntil(condition)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<3_000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    func settings(_ mode: AppMode, _ change: (inout StopTravelSettings) -> Void) -> StopTravelSettings {
        var settings = StopTravelSettings.defaults(for: mode)
        change(&settings)
        return settings
    }

    // MARK: Rendering

    private static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/superpowers/specs/gui-arrangement-snapshots")
    }

    private static var writesSnapshots: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("tmp_rovodev_write_snapshots").path)
    }

    /// App storage for the hosted window, so the appearance never touches the app's own
    /// preferences.
    private func storage(dark: Bool) -> UserDefaults {
        let name = "tmp_rovodev.pathchanger.snapshots.\(dark ? "dark" : "light")"
        suites.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(dark ? OrganicAppearance.dark.rawValue : OrganicAppearance.light.rawValue, forKey: "PathChanger.Appearance")
        defaults.set(true, forKey: "dismissedCoach")
        return defaults
    }

    func near(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool { abs(lhs - rhs) <= 0.5 }

    /// Closes every window and drops its content, so no view of an earlier render lays out again.
    func closeWindows() {
        for window in windows {
            window.contentView = nil
            window.close()
        }
        windows = []
    }

    @discardableResult
    func render<V: View>(_ view: V, size: CGSize, dark: Bool, name: String, titled: Bool = false) async -> NSView {
        let hosting = NSHostingView(rootView: view
            .defaultAppStorage(storage(dark: dark))
            .environment(\.colorScheme, dark ? .dark : .light))
        hosting.sizingOptions = []
        let window = titled ? TestAppWindow.make(size: size) : NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        windows.append(window)
        for _ in 0..<10 {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            await Task.yield()
        }
        if titled { await TestAppWindow.settle(window, hosting, size: size) }
        XCTAssertEqual(hosting.bounds.size, size, "harness: the host keeps its size (\(name))")
        write(container, name: "\(name)-\(dark ? "dark" : "light")")
        return container
    }

    private func write(_ view: NSView, name: String) {
        guard Self.writesSnapshots else { return }
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return XCTFail("no bitmap for \(name)")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return XCTFail("no PNG for \(name)") }
        let file = Self.directory.appendingPathComponent("\(Self.snapshotPhase)-\(name).png")
        XCTAssertNoThrow(try png.write(to: file))
    }

    func window(_ state: AppState, _ initial: ContentViewInitialState) -> some View {
        ContentView(initialState: initial)
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
    }

    private func renderWindow(_ state: AppState, _ initial: ContentViewInitialState, name: String) async {
        for dark in [false, true] {
            await render(window(state, initial), size: Self.windowSize, dark: dark, name: "window-\(name)", titled: true)
        }
    }

    // MARK: Whole window, per mode

    func testWindowTeleport() async {
        let state = makeState(mode: .teleport)
        await hold(s0, on: state, thenMode: .teleport)
        state.stageLocation(s2, for: .teleport)
        await renderWindow(state, ContentViewInitialState(mode: .teleport, cardOpen: true), name: "teleport")
    }

    func testWindowJumpIdle() async {
        let state = makeState(mode: .jump, stops: [s0, s1, s2])
        await renderWindow(state, ContentViewInitialState(mode: .jump, cardOpen: true), name: "jump-idle")
    }

    /// Jump, Realistic, one stop per Move: stop 1 placed, then a Move waiting the trip time.
    func testWindowJumpWaiting() async {
        let state = makeState(mode: .jump, stops: [s0, s1, s2], settings: settings(.jump) { $0.jumpTiming = .realistic })
        await state.startSimulation()
        XCTAssertEqual(state.jumpIndex, 1, "harness: stop 1 placed")
        await start(state) { state.stopProgress?.phase == .waitingToJump }
        await renderWindow(state, ContentViewInitialState(mode: .jump, cardOpen: true), name: "jump-waiting")
        XCTAssertEqual(state.stopProgress?.phase, .waitingToJump, "the run is still under way in the snapshot")
    }

    /// Two-Spot, Getting there = Jump, Realistic: the owner's 2026-11-04 run that waited
    /// 141 s before its jump.
    func testWindowTwoSpotWaitingOnARealisticJump() async {
        let state = makeState(mode: .twospot, stops: [s0, far], settings: settings(.twospot) {
            $0.arrival = .jump
            $0.jumpTiming = .realistic
            $0.holdSeconds = 0
        })
        await start(state) { state.stopProgress?.phase == .waitingToJump }
        await renderWindow(state, ContentViewInitialState(mode: .twospot, cardOpen: true), name: "twospot-waiting")
        XCTAssertEqual(state.stopProgress?.phase, .waitingToJump, "the run is still under way in the snapshot")
    }

    func testWindowMultiSpotRunning() async {
        let state = makeState(mode: .route, stops: [s0, s1, s2])
        await start(state) { state.stopProgress?.phase == .travelling && state.currentLocation != nil }
        await renderWindow(state, ContentViewInitialState(mode: .route, cardOpen: true), name: "multispot-running")
        XCTAssertEqual(state.stopProgress?.phase, .travelling, "the run is still under way in the snapshot")
    }

    func testWindowJoystick() async {
        let state = makeState(mode: .joystick)
        await hold(s0, on: state, thenMode: .joystick)
        await renderWindow(state, ContentViewInitialState(mode: .joystick, cardOpen: true), name: "joystick")
    }

    // MARK: Settings

    func testSettingsPresentation() async {
        let state = makeState(mode: .teleport)
        await hold(s0, on: state, thenMode: .teleport)
        await renderWindow(state, ContentViewInitialState(mode: .teleport, cardOpen: false, showSettings: true), name: "settings")
    }

    // MARK: Device discovery

    func testDeviceDiscovery() async {
        let state = makeState(mode: .teleport)
        let view = VStack(spacing: 0) {
            OrganicTitleBar(
                appState: state,
                showDeviceMenu: .constant(false),
                showSettings: .constant(false),
                appearanceRaw: .constant(OrganicAppearance.light.rawValue),
                onRefresh: {}
            )
            HStack {
                Spacer()
                OrganicDevicePopover(isPresented: .constant(true), connectionMode: state.deviceManager.connectionMode)
                    .clipShape(RoundedRectangle(cornerRadius: Organic.radiusMD, style: .continuous))
                    .shadow(color: Organic.shadow.opacity(0.16), radius: 16, y: 8)
                Spacer()
            }
            .padding(.top, 12)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Organic.bg)
        .environmentObject(state)
        .environmentObject(TunneldManager.shared)
        for dark in [false, true] {
            await render(view, size: CGSize(width: 1280, height: 420), dark: dark, name: "devices")
        }
    }

    // MARK: Tunnel pill

    private struct TunnelFixture {
        let name: String
        let phase: TunnelPillPhase
        let notice: TunnelNotice?

        /// The pill for this phase with a selected phone (the flags `TunnelPillModel` reads).
        var model: TunnelPillModel {
            TunnelPillModel.resolve(
                isRunning: phase == .live, requiresLocationQuitDecision: false,
                isWaitingForDevice: phase == .waitingForDevice,
                isStarting: phase == .connecting || phase == .waitingForDevice,
                isError: phase == .error || phase == .reconnecting,
                isAutoReconnecting: phase == .reconnecting, hasSelectedDevice: true
            )
        }
    }

    private var tunnelFixtures: [TunnelFixture] {
        [
            TunnelFixture(name: "idle", phase: .stopped, notice: nil),
            TunnelFixture(name: "starting", phase: .connecting, notice: nil),
            TunnelFixture(name: "waiting", phase: .waitingForDevice, notice: TunnelNotice.resolve(
                isWaitingForDevice: true, automaticReconnectNotice: nil, tunnelError: nil)),
            TunnelFixture(name: "running", phase: .live, notice: nil),
            TunnelFixture(name: "reconnecting", phase: .reconnecting, notice: TunnelNotice.resolve(
                isWaitingForDevice: false, isTunnelReconnecting: true,
                lastReconnectAttemptError: TunneldManager.wifiDeviceNotReachableMessage,
                automaticReconnectNotice: nil, tunnelError: nil)),
            TunnelFixture(name: "error", phase: .error, notice: TunnelNotice.resolve(
                isWaitingForDevice: false, automaticReconnectNotice: nil,
                tunnelError: TunneldManager.wifiUnlistedByUsbmuxMessage)),
        ]
    }

    func testTunnelPillStates() async {
        let state = makeState(mode: .teleport)
        for fixture in tunnelFixtures {
            let view = tunnelSection(fixture)
                .environmentObject(state)
                .environmentObject(TunneldManager.shared)
            for dark in [false, true] {
                await render(view, size: CGSize(width: 1280, height: 200), dark: dark, name: "tunnel-\(fixture.name)")
            }
        }
    }

    /// The tunnel section as the window shows it: the title bar's pill, and the notice strip
    /// right under the title bar.
    private func tunnelSection(_ fixture: TunnelFixture) -> some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                TunnelPillFace(model: fixture.model)
                Spacer()
            }
            .frame(height: WindowChrome.titleBarHeight)
            .background(Organic.surface)
            .overlay(alignment: .bottom) { Rectangle().fill(Organic.neutral400).frame(height: 1) }
            if let notice = fixture.notice {
                TunnelNoticeView(text: notice.text, isError: notice.isError)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Organic.bg)
    }
}

/// UI-001 / D8: the main window and its content share one minimum size, so the
/// window can never be resized below what the panels ask for. The audit saw the
/// panels clip when the window allowed 1100 points while the content asked for 1180.
@MainActor
final class WindowMinimumSizeTests: XCTestCase {
    private static let sharedFrame =
        ".frame(minWidth: WindowLayout.minimumContentSize.width, minHeight: WindowLayout.minimumContentSize.height)"

    func testTheWindowAndTheContentDeclareTheSameMinimum() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        // Both root branches of the window group: the main content and the dependency error.
        let roots = [
            "PathChanger/PathChangerApp.swift",
            "PathChanger/UI/ContentView.swift",
            "PathChanger/UI/DependencyErrorView.swift"
        ]
        for file in roots {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertEqual(
                source.components(separatedBy: Self.sharedFrame).count - 1, 1,
                "\(file) must size its root with WindowLayout.minimumContentSize"
            )
            // A window-scale numeric minimum (four or more digits, like the old 1100 or
            // 1180); small control frames such as `minWidth: 44` are not the root size.
            XCTAssertNil(
                source.range(of: #"\.frame\(minWidth: *[0-9]{4,}"#, options: .regularExpression),
                "\(file) must not declare a numeric window minimum of its own"
            )
        }
    }

    func testTheMinimumIsAtLeastWhatThePanelsNeed() {
        // WIN-2 (owner queue v2, 2026-12-08; was D8's 1150 x 740 floor, then WIN-1's 960 x 640): the minimum is
        // 800 x 560 and the location panel stays one row (LocationRowPlan compacts it); the layout tests check
        // every overlay from the minimum to full screen.
        XCTAssertEqual(WindowLayout.minimumContentSize, CGSize(width: 800, height: 560))
        XCTAssertEqual(WindowLayout.oneRowDesignSize, CGSize(width: 1180, height: 760))
    }

    func testTheContentAsksForExactlyTheSharedMinimum() throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        let state = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        let hosting = NSHostingView(rootView: ContentView()
            .environmentObject(state)
            .environmentObject(TunneldManager.shared)
            .defaultAppStorage(AppPreferences.store))
        XCTAssertEqual(hosting.fittingSize, WindowLayout.minimumContentSize)
    }
}

// MARK: - UI-005 map overlay insets

/// One measured window: the map's frame, MapKit's own views by kind, and the overlays
/// the app records (`MapOverlayFrames`), all in window coordinates with y down.
struct MapOverlayMeasurement {
    var map: CGRect = .null
    var mapKit: [String: [CGRect]] = [:]
    var overlays: [String: CGRect] = [:]

    /// The inset every overlay must keep: the designed `MapOverlayLayout.inset`, and never
    /// less than the margin MapKit keeps for its own Apple Maps logo, measured in the same
    /// window, so shrinking the constant cannot pass. Nil when the logo was not measured.
    var requiredInset: CGFloat? {
        guard let logo = mapKit["logo"]?.first, !map.isNull, logo.minX > map.minX else { return nil }
        return max(MapOverlayLayout.inset, logo.minX - map.minX)
    }
}

/// True when the two frames share an area; frames that only touch do not overlap.
func overlap(_ first: CGRect, _ second: CGRect) -> Bool {
    let shared = first.intersection(second)
    return !shared.isNull && shared.width > 0 && shared.height > 0
}

/// How far apart two trailing edges in the control column may measure: half a point, one
/// pixel on a 2x display. The column's `VStack(alignment: .trailing)` lines the edges up
/// exactly; on 4afb9a6 all four measured the same x to the point.
private let columnAlignmentTolerance: CGFloat = 0.5

private let mapKitViewKinds: [(kind: String, classFragment: String)] = [
    ("map", "MKMapView"), ("compass", "CompassView"), ("pitch", "PitchControl"),
    ("logo", "AppleLogo"), ("legal", "AttributionLabel")
]

extension GUIArrangementSnapshotTests {
    /// The minimum window and a large one. Light and Dark measured the same on 598ac22,
    /// so the layout is measured in Light.
    /// WIN-2: the minimum, 960 x 640, the one-row design window, two common sizes and a full-screen 16-inch display (1728 x 1117).
    static let overlayWindowSizes = [WindowLayout.minimumContentSize, CGSize(width: 960, height: 640), WindowLayout.oneRowDesignSize,
                                     CGSize(width: 1440, height: 900),
                                     CGSize(width: 1800, height: 1100), CGSize(width: 1728, height: 1117)]

    func measureOverlays(_ state: AppState, _ initial: ContentViewInitialState, size: CGSize, name: String,
                         legalWait: TimeInterval = 3) async -> MapOverlayMeasurement {
        // An earlier window's views keep laying out and would overwrite the shared records: take them down first.
        closeWindows()
        MapOverlayFrames.frames = [:]
        MapOverlayFrames.settled = [:]
        MapOverlayFrames.locationRow = nil
        let container = await render(window(state, initial), size: size, dark: false, name: "overlays-\(name)", titled: true)
        for _ in 0..<10 {
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            await Task.yield()
        }
        // MapKit can add its Legal link after the fixed settle on a loaded host (gate 62b642b run 3): wait for one,
        // at most `legalWait` seconds.
        let waitStart = ProcessInfo.processInfo.systemUptime
        await relayoutAndSettle(container, size: size, within: legalWait) {
            let mapKit = Self.mapKitMeasurement(container).mapKit
            return mapKit["logo"]?.count == 1 && mapKit["legal"]?.count == 1
        }
        lastLegalWait = ProcessInfo.processInfo.systemUptime - waitStart
        write(container, name: "overlays-\(name)-settled")
        lastMapKitInventory = Self.mapKitViewInventory(container)
        // The frames of this window's tree after its final layout pass, each recorded once.
        var result = Self.mapKitMeasurement(container)
        result.overlays = MapOverlayFrames.settled
        return result
    }

    /// CI-4 for one measurement: lays `container`'s window out one point wider and back, so every frame is recorded
    /// again at `size` itself (a frame recorded while the window was briefly another size is replaced), then keeps
    /// laying out, at most `seconds` (3 by default) with the same nudge every 0.3 s, until `ready` holds. A test that
    /// needs what `ready` checks still fails when the bound passes: it returns whether `ready` held.
    @discardableResult
    func relayoutAndSettle(_ container: NSView, size: CGSize, within seconds: TimeInterval = 3,
                           until ready: @escaping () -> Bool) async -> Bool {
        guard let window = container.window else {
            XCTFail("harness: the measured view has no window")
            return false
        }
        for width in [size.width + 1, size.width] {
            window.setContentSize(CGSize(width: width, height: size.height))
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            await Task.yield()
        }
        return await TestAppWindow.settle(window, container, size: size, within: seconds, until: ready)
    }

    /// The map and MapKit's own controls in `container`, in top-left coordinates; no overlays.
    static func mapKitMeasurement(_ container: NSView) -> MapOverlayMeasurement {
        var result = MapOverlayMeasurement()
        func walk(_ view: NSView) {
            guard !view.isHidden, view.alphaValue > 0 else { return }
            let className = String(describing: type(of: view))
            if let kind = mapKitViewKinds.first(where: { className.contains($0.classFragment) })?.kind {
                var frame = view.convert(view.bounds, to: container)
                frame.origin.y = container.bounds.height - frame.maxY
                if kind == "map" { result.map = frame } else { result.mapKit[kind, default: []].append(frame) }
            }
            view.subviews.forEach(walk)
        }
        walk(container)
        return result
    }

    func label(_ size: CGSize) -> String { "\(Int(size.width))×\(Int(size.height))" }

    /// UI-005: MapKit's scale, compass and pitch control and the zoom buttons form one column
    /// at the map's trailing edge: each ends one inset in from that edge (no closer and no
    /// further), on the zoom buttons' trailing edge, none on top of another or of the
    /// coordinate footer, and each one inset above the bottom edge. On 598ac22 MapKit drew the
    /// pitch control over the zoom buttons. MapKit hides its scale until the map zooms, so at
    /// rest the scale is measured by its zero-size slot, which keeps the column's trailing edge.
    func testMapControlsShareOneColumnInsetFromTheEdges() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        for size in Self.overlayWindowSizes {
            let state = makeState(mode: .teleport)
            await hold(s0, on: state, thenMode: .teleport)
            let measured = await measureOverlays(state, ContentViewInitialState(mode: .teleport), size: size, name: "controls-\(label(size))")
            XCTAssertEqual(measured.mapKit["compass"]?.count, 1, "harness: one MapKit compass (\(label(size)))")
            XCTAssertEqual(measured.mapKit["pitch"]?.count, 1, "harness: one MapKit pitch control (\(label(size)))")
            guard let compass = measured.mapKit["compass"]?.first, let pitch = measured.mapKit["pitch"]?.first,
                  let zoom = measured.overlays["zoomStack"], let footer = measured.overlays["mapFooterContent"], !measured.map.isNull else {
                XCTFail("harness: map, compass, pitch control, zoom buttons and coordinate footer measured (\(label(size))): \(measured)")
                continue
            }
            guard let required = measured.requiredInset else {
                XCTFail("harness: MapKit's logo margin measured (\(label(size))): \(measured)")
                continue
            }
            guard let scale = measured.overlays["mapScale"] else {
                XCTFail("harness: the scale's slot measured (\(label(size))): \(measured)")
                continue
            }
            let controls = ["scale": scale, "compass": compass, "pitch control": pitch, "zoom buttons": zoom]
            let all = controls.merging(["coordinate footer": footer]) { first, _ in first }
            let names = all.keys.sorted()
            for (index, first) in names.enumerated() {
                for second in names[(index + 1)...] {
                    XCTAssertFalse(overlap(all[first]!, all[second]!),
                                   "\(first) \(all[first]!) overlaps \(second) \(all[second]!) (\(label(size)))")
                }
            }
            for (name, frame) in controls {
                XCTAssertGreaterThanOrEqual(measured.map.maxX - frame.maxX, required,
                                            "\(name) \(frame) is one inset from the map's trailing edge \(measured.map.maxX) (\(label(size)))")
                XCTAssertLessThanOrEqual(measured.map.maxX - frame.maxX, required + columnAlignmentTolerance,
                                         "\(name) \(frame) sits at the map's trailing edge \(measured.map.maxX), one inset in (\(label(size)))")
                XCTAssertEqual(frame.maxX, zoom.maxX, accuracy: columnAlignmentTolerance,
                               "\(name) \(frame) shares the column's trailing edge with the zoom buttons \(zoom) (\(label(size)))")
                XCTAssertGreaterThanOrEqual(measured.map.maxY - frame.maxY, required,
                                            "\(name) \(frame) is one inset above the map's bottom edge \(measured.map.maxY) (\(label(size)))")
            }
        }
    }

    /// UX-7 + owner side-drawer polish: at rest the panel handle sits flush at the map's leading edge
    /// (`MapOverlayLayout.panelHandleRestingLeading == 0`) so the mode card pops out from the window edge.
    /// An open card, the mode card or the Saved card, carries it on its trailing edge: no gap (within 0.5 pt),
    /// the handle within the card's height, so the card appears to come out of the handle.
    func testThePanelHandleRestsInsetAndIsAttachedToAnOpenCard() async throws {
        try PathChangerTestEnvironment.skipUnlessAppHosted("Measures the app's window, MapKit or sheet layout with its localized strings, which needs the app host.")
        XCTAssertEqual(MapOverlayLayout.panelHandleRestingLeading, 0,
                       "resting panel handle must hug the window's leading edge instead of floating out into the map")
        for size in Self.overlayWindowSizes {
            let closed = await measureOverlays(makeState(mode: .jump, stops: [s0]), ContentViewInitialState(mode: .jump, cardOpen: false),
                                               size: size, name: "handle-closed-\(label(size))")
            if let handle = closed.overlays["panelHandle"] {
                XCTAssertEqual(handle.minX - closed.map.minX, MapOverlayLayout.panelHandleRestingLeading, accuracy: 0.5,
                               "closed: the handle \(handle) rests flush against the map's leading edge (\(label(size)))")
                // Vertical resting place unchanged: 17×46 handle whose centre is 26 pt below the map's centre.
                XCTAssertEqual(handle.midY - closed.map.midY, 26, accuracy: 0.5, "closed: the handle keeps its resting height (\(label(size)))")
                XCTAssertEqual(handle.size, CGSize(width: 17, height: 46), "closed: the handle keeps its size (\(label(size)))")
            } else {
                XCTFail("harness: handle and map measured with the card closed (\(label(size))): \(closed)")
            }
            let open = await measureOverlays(makeState(mode: .jump, stops: [s0]), ContentViewInitialState(mode: .jump, cardOpen: true),
                                             size: size, name: "handle-open-\(label(size))")
            let saved = await measureOverlays(makeState(mode: .teleport), ContentViewInitialState(mode: .teleport, savedOpen: true),
                                              size: size, name: "handle-saved-\(label(size))")
            for (name, measured, cardKey) in [("open", open, "modeCard"), ("saved", saved, "savedCard")] {
                guard let handle = measured.overlays["panelHandle"], let card = measured.overlays[cardKey] else {
                    XCTFail("harness: handle and \(cardKey) measured (\(name), \(label(size))): \(measured)")
                    continue
                }
                XCTAssertEqual(handle.minX, card.maxX, accuracy: 0.5,
                               "\(name): the handle \(handle) touches the trailing edge of \(cardKey) \(card) (\(label(size)))")
                XCTAssertTrue(handle.minY >= card.minY - 0.5 && handle.maxY <= card.maxY + 0.5,
                              "\(name): the handle \(handle) lies along \(cardKey) \(card) (\(label(size)))")
                XCTAssertEqual(handle.midY, card.midY, accuracy: 0.5, "\(name): the handle is centred on \(cardKey) (\(label(size)))")
            }
        }
    }
}
