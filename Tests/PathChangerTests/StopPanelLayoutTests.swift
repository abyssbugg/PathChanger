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
    /// "before" for the arrangement as it was, "after" once the redesign lands.
    static let snapshotPhase = "after"
    static let windowSize = CGSize(width: 1280, height: 800)

    private let s0 = LocationCoordinate(latitude: 35.68000, longitude: 139.76000)
    private let s1 = LocationCoordinate(latitude: 35.68090, longitude: 139.76000)
    private let s2 = LocationCoordinate(latitude: 35.68090, longitude: 139.76110)
    /// About 200 m north of `s0`: a Realistic jump at walking speed waits about 2:20.
    private let far = LocationCoordinate(latitude: 35.68180, longitude: 139.76000)

    private var gates: [DelayGate] = []
    private var runs: [Task<Void, Never>] = []
    private var states: [AppState] = []
    private var windows: [NSWindow] = []
    private var suites: [String] = []

    override func tearDown() async throws {
        for state in states { await state.stopSimulation() }
        gates.forEach { $0.releaseAll() }
        for run in runs { await run.value }
        windows.forEach { $0.close() }
        for suite in Set(suites) {
            UserDefaults.standard.removePersistentDomain(forName: suite)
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

    private func makeState(mode: AppMode, stops: [LocationCoordinate] = [], settings: StopTravelSettings? = nil) -> AppState {
        let gate = DelayGate()
        gates.append(gate)
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: PanelAckInjector(),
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
    private func hold(_ coordinate: LocationCoordinate, on state: AppState, thenMode mode: AppMode) async {
        state.activeMode = .teleport
        state.stageLocation(coordinate, for: .teleport)
        await state.startSimulation()
        XCTAssertEqual(state.currentLocation, coordinate, "harness: the location is held")
        state.activeMode = mode
    }

    private func start(_ state: AppState, until condition: @escaping () -> Bool) async {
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

    private func settings(_ mode: AppMode, _ change: (inout StopTravelSettings) -> Void) -> StopTravelSettings {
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

    @discardableResult
    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, name: String, titled: Bool = false) async -> NSView {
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

    private func window(_ state: AppState, _ initial: ContentViewInitialState) -> some View {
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
        // D8: the panels need about 1150 points of width; below that they clip.
        XCTAssertGreaterThanOrEqual(WindowLayout.minimumContentSize.width, 1150)
        XCTAssertGreaterThanOrEqual(WindowLayout.minimumContentSize.height, 740)
    }

    func testTheContentAsksForExactlyTheSharedMinimum() {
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
private struct MapOverlayMeasurement {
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
private func overlap(_ first: CGRect, _ second: CGRect) -> Bool {
    let shared = first.intersection(second)
    return !shared.isNull && shared.width > 0 && shared.height > 0
}

/// One bottom-leading overlay case: the mode, whether its card is open, and the
/// recorded overlay to check.
private struct BottomLeadingCase {
    let name: String
    let mode: AppMode
    let cardOpen: Bool
    let overlay: String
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
    fileprivate static let overlayWindowSizes = [WindowLayout.minimumContentSize, CGSize(width: 1800, height: 1100)]

    private func measureOverlays(_ state: AppState, _ initial: ContentViewInitialState, size: CGSize, name: String) async -> MapOverlayMeasurement {
        MapOverlayFrames.frames = [:]
        let container = await render(window(state, initial), size: size, dark: false, name: "overlays-\(name)", titled: true)
        for _ in 0..<10 {
            container.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            await Task.yield()
        }
        var result = MapOverlayMeasurement(overlays: MapOverlayFrames.frames)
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

    private func label(_ size: CGSize) -> String { "\(Int(size.width))×\(Int(size.height))" }

    /// UI-005: MapKit's scale, compass and pitch control and the zoom buttons form one column
    /// at the map's trailing edge: each ends one inset in from that edge (no closer and no
    /// further), on the zoom buttons' trailing edge, none on top of another or of the
    /// coordinate footer, and each one inset above the bottom edge. On 598ac22 MapKit drew the
    /// pitch control over the zoom buttons. MapKit hides its scale until the map zooms, so at
    /// rest the scale is measured by its zero-size slot, which keeps the column's trailing edge.
    func testMapControlsShareOneColumnInsetFromTheEdges() async {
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

    /// UI-005: the joystick dial and a tall mode card end one inset above MapKit's Apple
    /// Maps logo and Legal link, and one inset from the map's leading edge. On 598ac22 the
    /// dial overlapped the logo and the Jump card covered both at 1180×760.
    func testBottomLeadingOverlaysStayClearOfMapKitsAttribution() async {
        let cases = [
            BottomLeadingCase(name: "joystick", mode: .joystick, cardOpen: false, overlay: "joystickDial"),
            BottomLeadingCase(name: "jump", mode: .jump, cardOpen: true, overlay: "modeCard")
        ]
        for size in Self.overlayWindowSizes {
            for item in cases {
                let state = makeState(mode: item.mode, stops: item.mode == .jump ? [s0] : [])
                let measured = await measureOverlays(state, ContentViewInitialState(mode: item.mode, cardOpen: item.cardOpen),
                                              size: size, name: "attribution-\(item.name)-\(label(size))")
                let attribution = ["Apple Maps logo": measured.mapKit["logo"] ?? [], "Legal link": measured.mapKit["legal"] ?? []]
                guard let overlay = measured.overlays[item.overlay], attribution.values.allSatisfy({ $0.count == 1 }),
                      let required = measured.requiredInset else {
                    XCTFail("harness: \(item.overlay), one logo and one Legal link measured (\(item.name), \(label(size))): \(measured)")
                    continue
                }
                XCTAssertGreaterThanOrEqual(overlay.minX - measured.map.minX, required,
                                            "\(item.overlay) \(overlay) is one inset from the map's leading edge (\(label(size)))")
                for (name, frames) in attribution {
                    let frame = frames[0]
                    guard frame.minX < overlay.maxX, overlay.minX < frame.maxX else { continue }
                    XCTAssertGreaterThanOrEqual(frame.minY - overlay.maxY, required,
                                                "\(item.overlay) \(overlay) ends one inset above MapKit's \(name) \(frame) (\(label(size)))")
                }
            }
        }
    }

    /// UI-005: the panel handle sits one inset from the map's leading edge, and one inset
    /// beside an open card, the mode card or the Saved card, instead of under it. On 598ac22
    /// it sat at x = 0 and the open card, drawn above it from x = 16, covered it.
    func testThePanelHandleIsInsetAndSitsBesideAnOpenCard() async {
        for size in Self.overlayWindowSizes {
            let closed = await measureOverlays(makeState(mode: .jump, stops: [s0]), ContentViewInitialState(mode: .jump, cardOpen: false),
                                               size: size, name: "handle-closed-\(label(size))")
            if let handle = closed.overlays["panelHandle"], let required = closed.requiredInset {
                XCTAssertGreaterThanOrEqual(handle.minX - closed.map.minX, required,
                                            "closed: the handle \(handle) is one inset from the map's leading edge (\(label(size)))")
            } else {
                XCTFail("harness: handle and map measured with the card closed (\(label(size))): \(closed)")
            }
            let open = await measureOverlays(makeState(mode: .jump, stops: [s0]), ContentViewInitialState(mode: .jump, cardOpen: true),
                                             size: size, name: "handle-open-\(label(size))")
            guard let handle = open.overlays["panelHandle"], let card = open.overlays["modeCard"], let required = open.requiredInset else {
                XCTFail("harness: handle and card measured with the card open (\(label(size))): \(open)")
                continue
            }
            XCTAssertFalse(overlap(handle, card), "open: the handle \(handle) is not under the card \(card) (\(label(size)))")
            XCTAssertGreaterThanOrEqual(handle.minX - card.maxX, required,
                                        "open: the handle \(handle) sits one inset beside the card \(card) (\(label(size)))")
            let saved = await measureOverlays(makeState(mode: .teleport), ContentViewInitialState(mode: .teleport, savedOpen: true),
                                              size: size, name: "handle-saved-\(label(size))")
            guard let savedHandle = saved.overlays["panelHandle"], let savedCard = saved.overlays["savedCard"],
                  let savedRequired = saved.requiredInset else {
                XCTFail("harness: handle and Saved card measured with the Saved card open (\(label(size))): \(saved)")
                continue
            }
            XCTAssertFalse(overlap(savedHandle, savedCard),
                           "saved: the handle \(savedHandle) is not under the Saved card \(savedCard) (\(label(size)))")
            XCTAssertGreaterThanOrEqual(savedHandle.minX - savedCard.maxX, savedRequired,
                                        "saved: the handle \(savedHandle) sits one inset beside the Saved card \(savedCard) (\(label(size)))")
        }
    }
}

// MARK: - UX-3 three stacked bars (D-UX4)

extension GUIArrangementSnapshotTests {
    /// UX-3 (D-UX4): three separate full-width bars 8 pt apart, 174 pt in all: search; the five modes,
    /// centred; the status row ending with Reapply, Clear and Saved & History. The mode and Saved cards
    /// start below the last bar, at the minimum and a large window (before: one block, Saved among the modes).
    func testTheLocationPanelIsThreeStackedBars() async {
        let keys = ["locationBar.search", "locationBar.modes", "locationBar.status", "modeGroup", "savedHistoryButton"]
        var problems: [String] = []
        if LocationPanelMetrics.height != 174 { problems.append("panel height \(LocationPanelMetrics.height), not 174") }
        for size in Self.overlayWindowSizes {
            let cases = [("card", "modeCard", ContentViewInitialState(mode: .jump, cardOpen: true)),
                         ("saved", "savedCard", ContentViewInitialState(mode: .teleport, savedOpen: true))]
            for (name, cardKey, initial) in cases {
                let measured = await measureOverlays(makeState(mode: initial.mode, stops: [s0]), initial,
                                                     size: size, name: "bars-\(name)-\(label(size))")
                let place = "(\(name), \(label(size)))"
                let frames = keys.compactMap { measured.overlays[$0] }
                guard frames.count == keys.count, let card = measured.overlays[cardKey] else {
                    problems.append("not measured \(place): \((keys + [cardKey]).filter { measured.overlays[$0] == nil })")
                    continue
                }
                problems += barProblems(frames, card: card, cardKey: cardKey, zoom: measured.overlays["zoomStack"], at: place)
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// The UX-3 checks for one window: bar sizes, 8 pt gaps, 174 pt, centred modes, Saved in the status bar, card below.
    private func barProblems(_ frames: [CGRect], card: CGRect, cardKey: String, zoom: CGRect?, at place: String) -> [String] {
        let near = { (first: CGFloat, second: CGFloat) in abs(first - second) <= 0.5 }
        var found: [String] = []
        let (search, modes, status, group, saved) = (frames[0], frames[1], frames[2], frames[3], frames[4])
        for (bar, frame, height) in [("search", search, LocationPanelMetrics.searchBarHeight),
                                     ("modes", modes, LocationPanelMetrics.modeBarHeight),
                                     ("status", status, LocationPanelMetrics.statusRowHeight)] {
            if !near(frame.height, height) { found.append("\(bar) bar is \(frame.height) pt tall, not \(height) \(place)") }
            if !near(frame.minX, search.minX) || !near(frame.width, search.width) {
                found.append("\(bar) bar \(frame) does not span the panel's width \(search) \(place)")
            }
        }
        if !near(modes.minY - search.maxY, 8) || !near(status.minY - modes.maxY, 8) {
            found.append("bars are not 8 pt apart: search \(search), modes \(modes), status \(status) \(place)")
        }
        if !near(status.maxY - search.minY, 174) { found.append("panel spans \(status.maxY - search.minY) pt, not 174 \(place)") }
        if !near(group.midX, modes.midX) || !modes.contains(group) {
            found.append("the modes \(group) are not centred in their bar \(modes) \(place)")
        }
        if !status.contains(saved) || overlap(saved, modes) {
            found.append("Saved & History \(saved) is not in the status bar \(status) \(place)")
        }
        if card.minY < status.maxY { found.append("\(cardKey) \(card) starts above the last bar \(status) \(place)") }
        if let zoom, [search, modes, status].contains(where: { overlap($0, zoom) }) {
            found.append("a bar covers the zoom buttons \(zoom) \(place)")
        }
        return found
    }

    /// UX-3 (owner option A, 2026-12-04): at the minimum window every mode card, a running Jump card and the
    /// Saved card start below the bars and end one inset above the map bottom; Move and Reset stay reachable.
    func testEveryCardFitsUnderTheBarsAtTheMinimumWindow() async {
        struct FitCase { let name: String; let state: AppState; let initial: ContentViewInitialState; let key: String }
        var cases: [FitCase] = [AppMode.teleport, .twospot, .route, .joystick].map { mode in
            FitCase(name: mode.rawValue, state: makeState(mode: mode, stops: [.teleport, .joystick].contains(mode) ? [s0] : [s0, s1, s2]),
                    initial: ContentViewInitialState(mode: mode, cardOpen: true), key: "modeCard")
        }
        let jump = makeState(mode: .jump, stops: [s0, s1, s2], settings: settings(.jump) { $0.jumpTiming = .realistic })
        await jump.startSimulation()
        await start(jump) { jump.stopProgress?.phase == .waitingToJump }
        cases += [FitCase(name: "Jump running", state: jump, initial: ContentViewInitialState(mode: .jump, cardOpen: true), key: "modeCard"),
                  FitCase(name: "Saved", state: makeState(mode: .teleport), initial: ContentViewInitialState(mode: .teleport, savedOpen: true), key: "savedCard")]
        var problems: [String] = []
        for fit in cases {
            let (name, key) = (fit.name, fit.key)
            let measured = await measureOverlays(fit.state, fit.initial, size: WindowLayout.minimumContentSize, name: "fit-\(name)")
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
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
