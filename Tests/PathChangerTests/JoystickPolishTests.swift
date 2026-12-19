//
//  JoystickPolishTests.swift
//  PathChangerTests
//
//  Joystick polish (PRODUCT_REQUIREMENTS 3.5, owner decision 2026-11-02): the last
//  heading stays shown after the stick is released until the next movement or Clear,
//  and Joystick speed comes only from its own speed control.
//

import XCTest
@testable import PathChanger

@MainActor
final class JoystickPolishTests: XCTestCase {
    private let start = LocationCoordinate(latitude: 35.68000, longitude: 139.76000)
    private let session = LocationSessionIdentity(
        stableDeviceID: "joystick-polish-device",
        transport: .usb,
        endpointClass: .direct,
        generation: 1
    )

    private func makeState(
        injector: FakeLocationInjector,
        direction: CGPoint = CGPoint(x: 1, y: 0),
        defaults: UserDefaults? = nil
    ) -> AppState {
        let state = AppState(
            startBackgroundServices: false,
            locationInjector: injector,
            stopTravelSettingsDefaults: defaults,
            routeDelay: { _ in }
        )
        state.selectedDevice = Device(id: "joystick-polish-device", displayName: "Joystick Device", connectionType: .usb)
        state.isTunneldRunning = true
        state.activeMode = .joystick
        state.stageLocation(start, for: .joystick)
        state.joystickDirection = direction
        state.locationSessionCoordinator.connectionReady(session)
        return state
    }

    /// Engages the joystick and acknowledges its start point; the first step is then pending.
    private func engage(_ state: AppState, _ fake: FakeLocationInjector) async {
        let engagement = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await engagement.value
        await fake.waitUntilApplicationPending()
    }

    private func appliedRequests(_ fake: FakeLocationInjector) async -> [LocationApplicationRequest] {
        await fake.calls().compactMap { call -> LocationApplicationRequest? in
            if case .apply(let request) = call { return request }
            return nil
        }
    }

    // MARK: - Heading readout (pure)

    func testHeadingTextPrefersTheLiveStickThenTheLastHeading() {
        XCTAssertEqual(JoystickReadout.headingText(live: CGPoint(x: 1, y: 0), last: nil), "90°")
        XCTAssertEqual(JoystickReadout.headingText(live: CGPoint(x: 0, y: 1), last: 200), "0°", "an engaged stick wins over the last heading")
        XCTAssertEqual(JoystickReadout.headingText(live: .zero, last: 45), "45°")
        XCTAssertEqual(JoystickReadout.headingText(live: CGPoint(x: 0.01, y: 0.01), last: 270), "270°", "a stick inside the dead zone is released")
        XCTAssertEqual(JoystickReadout.headingText(live: .zero, last: 359.7), "0°", "a heading rounds within 0-359")
        XCTAssertEqual(JoystickReadout.headingText(live: .zero, last: nil), "—")
    }

    func testHeadingAccessibilityLabelIsHumanText() {
        XCTAssertEqual(JoystickReadout.headingAccessibilityLabel(live: .zero, last: 45), "Heading 45 degrees")
        XCTAssertEqual(JoystickReadout.headingAccessibilityLabel(live: CGPoint(x: -1, y: 0), last: nil), "Heading 270 degrees")
        XCTAssertEqual(JoystickReadout.headingAccessibilityLabel(live: .zero, last: nil), "Heading not set")
    }

    func testHeadingDegreesFollowsCompassBearings() {
        XCTAssertEqual(JoystickReadout.degrees(CGPoint(x: 0, y: 1)), 0, accuracy: 1e-9)
        XCTAssertEqual(JoystickReadout.degrees(CGPoint(x: 1, y: 0)), 90, accuracy: 1e-9)
        XCTAssertEqual(JoystickReadout.degrees(CGPoint(x: 0, y: -1)), 180, accuracy: 1e-9)
        XCTAssertEqual(JoystickReadout.degrees(CGPoint(x: -1, y: 0)), 270, accuracy: 1e-9)
    }

    // MARK: - Last heading (AppState)

    func testAcknowledgedStepKeepsItsHeadingAfterReleaseAndDisengage() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 1, y: 0))
        await engage(state, fake)
        XCTAssertNil(state.lastJoystickHeadingDegrees, "the start point is not a movement step")

        await fake.releaseNextApplication(session: session)  // step 1, east
        await fake.waitUntilApplicationPending()               // step 2 sent: step 1 processed
        XCTAssertEqual(state.lastJoystickHeadingDegrees ?? -1, 90, accuracy: 1e-6)

        state.updateJoystickDirection(.zero)  // the stick is released
        XCTAssertEqual(state.lastJoystickHeadingDegrees ?? -1, 90, accuracy: 1e-6)
        XCTAssertEqual(JoystickReadout.headingText(live: state.joystickDirection, last: state.lastJoystickHeadingDegrees), "90°")

        state.disengageJoystick()
        XCTAssertEqual(state.joystickDirection, .zero)
        XCTAssertEqual(state.lastJoystickHeadingDegrees ?? -1, 90, accuracy: 1e-6, "disengage holds the last heading")
        XCTAssertEqual(JoystickReadout.headingText(live: state.joystickDirection, last: state.lastJoystickHeadingDegrees), "90°")
        await fake.releaseNextApplication(session: session)
    }

    func testFailedStepDoesNotRecordItsHeading() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 1, y: 0))
        state.smoothTurns = false
        await engage(state, fake)

        // Step 1 (east) is already computed and pending; step 2 reads the new direction.
        state.updateJoystickDirection(CGPoint(x: 0, y: 1))
        await fake.failNextApplication(code: "timeout")  // step 1 is not acknowledged
        await fake.waitUntilApplicationPending()          // step 2 sent: step 1 processed
        XCTAssertNil(state.lastJoystickHeadingDegrees, "an unacknowledged step must not show as the heading")

        await fake.releaseNextApplication(session: session)  // step 2, north, acknowledged
        await fake.waitUntilApplicationPending()
        XCTAssertEqual(state.lastJoystickHeadingDegrees ?? -1, 0, accuracy: 1e-6)

        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
    }

    func testRecordedHeadingIsTheSmoothedDirectionActuallyApplied() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 1, y: 0))
        state.smoothTurns = true
        await engage(state, fake)

        // Step 1 (east, no previous heading) is already computed; step 2 reads north.
        state.updateJoystickDirection(CGPoint(x: 0, y: 1))
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()               // step 2, blended toward north
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()

        // 90° blended 35 % toward 0°: 58.5°, not the raw stick's 0°.
        XCTAssertEqual(state.lastJoystickHeadingDegrees ?? -1, 58.5, accuracy: 1e-6)
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
    }

    func testSuccessfulClearForgetsTheLastHeading() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake)
        await engage(state, fake)
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
        XCTAssertNotNil(state.lastJoystickHeadingDegrees)

        await state.clearLocation()

        XCTAssertTrue(state.locationSessionCoordinator.state.application == .idle)
        XCTAssertNil(state.lastJoystickHeadingDegrees)
        XCTAssertEqual(JoystickReadout.headingText(live: state.joystickDirection, last: state.lastJoystickHeadingDegrees), "—")
    }

    func testFailedClearKeepsTheLastHeading() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake)
        await engage(state, fake)
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
        let heading = state.lastJoystickHeadingDegrees
        XCTAssertNotNil(heading)

        await fake.setShouldFailClear(true)
        await state.clearLocation()

        XCTAssertEqual(state.lastJoystickHeadingDegrees, heading, "the spoof is still held, so its heading stays")
    }

    func testMoveInAnotherModeForgetsTheLastHeading() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake)
        await engage(state, fake)
        await fake.releaseNextApplication(session: session)
        await fake.waitUntilApplicationPending()
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
        XCTAssertNotNil(state.lastJoystickHeadingDegrees)

        state.activeMode = .teleport
        XCTAssertNotNil(state.lastJoystickHeadingDegrees, "changing mode alone is not a movement")
        state.stageLocation(LocationCoordinate(latitude: 35.69, longitude: 139.77), for: .teleport)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        XCTAssertNil(state.lastJoystickHeadingDegrees)
        await fake.releaseNextApplication(session: session)
        await move.value
        XCTAssertNil(state.lastJoystickHeadingDegrees)
    }

    // MARK: - Joystick speed

    func testJoystickStepUsesJoystickSpeedNotTheTravelMode() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 0, y: 1))
        state.autoSpeed = true
        state.simulationSpeed = .driving  // 15.6 m/s travel preset
        state.updateFrequencyHz = 5
        state.joystickSpeed = 10
        await engage(state, fake)

        let requests = await appliedRequests(fake)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].coordinate, start)
        XCTAssertEqual(Geo.distance(from: start, to: requests[1].coordinate), 10 * 0.2, accuracy: 0.02)
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
    }

    func testJoystickStepUsesJoystickSpeedNotTheCustomTravelSpeed() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 0, y: 1))
        state.autoSpeed = false
        state.customSpeedMps = 1
        state.updateFrequencyHz = 4
        state.joystickSpeed = 8
        await engage(state, fake)

        let requests = await appliedRequests(fake)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Geo.distance(from: start, to: requests[1].coordinate), 8 * 0.25, accuracy: 0.02)
        state.disengageJoystick()
        await fake.releaseNextApplication(session: session)
    }

    func testJoystickSpeedAndTravelSpeedAreIndependent() {
        let state = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        state.autoSpeed = false
        state.customSpeedMps = 4
        state.updateFrequencyHz = 5
        state.joystickSpeed = 20
        XCTAssertEqual(state.routeStepMeters, 0.8, accuracy: 1e-9, "joystick speed must not change route steps")
        XCTAssertEqual(state.effectiveMetersPerSecond, 4, accuracy: 1e-9, "joystick speed must not change stop-run speed")

        state.joystickSpeed = 7
        state.autoSpeed = true
        state.simulationSpeed = .driving
        state.setSpeed(.cycling)
        state.autoSpeed = false
        state.customSpeedMps = 12
        XCTAssertEqual(state.joystickSpeed, 7, accuracy: 1e-9, "travel settings must not change joystick speed")
    }

    func testJoystickSpeedDefaultsClampsAndPersists() throws {
        // One fixed suite, cleared before and after: a suite per run left one plist
        // behind for every run (TestSuiteNamingSourceTests).
        let suite = "com.pathchanger.tests.joystick-speed"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector(), stopTravelSettingsDefaults: defaults)
        XCTAssertEqual(first.joystickSpeed, 5, accuracy: 1e-9)
        first.joystickSpeed = 100
        XCTAssertEqual(first.joystickSpeed, 30, accuracy: 1e-9)
        first.joystickSpeed = 0.2
        XCTAssertEqual(first.joystickSpeed, 1, accuracy: 1e-9)
        first.joystickSpeed = .nan
        XCTAssertEqual(first.joystickSpeed, 1, accuracy: 1e-9, "a non-finite value is ignored")
        first.joystickSpeed = 12.5
        XCTAssertEqual(defaults.double(forKey: "joystickSpeedMps"), 12.5, accuracy: 1e-9)

        let second = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector(), stopTravelSettingsDefaults: defaults)
        XCTAssertEqual(second.joystickSpeed, 12.5, accuracy: 1e-9)

        defaults.set(99.0, forKey: "joystickSpeedMps")
        let third = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector(), stopTravelSettingsDefaults: defaults)
        XCTAssertEqual(third.joystickSpeed, 30, accuracy: 1e-9, "a stored value out of range is clamped")

        let memoryOnly = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        memoryOnly.joystickSpeed = 9
        XCTAssertEqual(memoryOnly.joystickSpeed, 9, accuracy: 1e-9)
        let fresh = AppState(startBackgroundServices: false, locationInjector: FakeLocationInjector())
        XCTAssertEqual(fresh.joystickSpeed, 5, accuracy: 1e-9, "tests keep joystick speed in memory")
    }

    func testShownSpeedIsJoystickSpeedOnlyWhileTheJoystickMoves() async {
        let fake = FakeLocationInjector()
        let state = makeState(injector: fake, direction: CGPoint(x: 0, y: 1))
        state.autoSpeed = false
        state.customSpeedMps = 1
        state.joystickSpeed = 10
        XCTAssertEqual(state.shownMovementSpeedMetersPerSecond, 0, "nothing moves yet")

        await engage(state, fake)
        XCTAssertEqual(state.locationSessionCoordinator.state.movement, .moving(.joystick))
        XCTAssertEqual(state.shownMovementSpeedMetersPerSecond, 10, accuracy: 1e-9)

        state.disengageJoystick()
        XCTAssertEqual(state.shownMovementSpeedMetersPerSecond, 0)
        await fake.releaseNextApplication(session: session)
    }

    // MARK: - Card wiring (source)

    func testJoystickCardUsesItsOwnSpeedAndHumanHeadingLabel() throws {
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        let blockStart = try XCTUnwrap(card.range(of: "private var joystickBlock: some View {"))
        let rest = card[blockStart.upperBound...]
        let blockEnd = try XCTUnwrap(rest.range(of: "private var toggleBlock"))
        let block = String(rest[..<blockEnd.lowerBound])

        XCTAssertTrue(block.contains("$appState.joystickSpeed"), "the joystick slider binds joystick speed")
        XCTAssertFalse(block.contains("customSpeedMps"), "the joystick card must not read the travel speed")
        XCTAssertFalse(block.contains("effectiveMetersPerSecond"), "the joystick SPEED readout must not show the travel speed")
        XCTAssertFalse(block.contains("isAuto"), "travel modes do not apply to Joystick, so no Auto toggle")
        XCTAssertTrue(block.contains("appState.joystickSpeed : 0"), "SPEED shows joystick speed while moving, else 0")
        XCTAssertTrue(card.contains("JoystickReadout.headingText(live: appState.joystickDirection, last: appState.lastJoystickHeadingDegrees)"))
        XCTAssertTrue(card.contains("JoystickReadout.headingAccessibilityLabel(live: appState.joystickDirection, last: appState.lastJoystickHeadingDegrees)"))
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
}

// MARK: - Arrow keys while the Settings panel is shown (review 2026-11-04 round 2 issue 8)

/// The centred Settings panel dims the window, yet the joystick's app-local arrow-key
/// monitor kept steering the phone behind it. While the panel is shown the keys go to the
/// panel; a key still held from before is released once, so the phone stops.
final class JoystickKeyRouterTests: XCTestCase {
    private let up: UInt16 = 126
    private let left: UInt16 = 123

    /// Steering is allowed only in the joystick's own window with no panel, no text
    /// input focused and no modifiers held.
    private func context(
        panel: Bool = false,
        textInput: Bool = false,
        modifiers: Bool = false,
        joystickWindow: Bool = true
    ) -> JoystickKeyContext {
        JoystickKeyContext(
            settingsPanelShown: panel,
            firstResponderIsTextInput: textInput,
            hasModifierKeys: modifiers,
            isJoystickWindow: joystickWindow
        )
    }

    func testArrowKeysSteerWhileNoPanelIsShown() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context()),
                       .steer(CGPoint(x: 0, y: 1)))
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: false, context: context()), .release)
        XCTAssertEqual(router.handle(keyCode: 0, isKeyDown: true, context: context()), .passThrough,
                       "other keys are not the joystick's")
    }

    func testArrowKeysNeverSteerWhileTheSettingsPanelIsShown() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(panel: true)), .passThrough)
        XCTAssertEqual(router.handle(keyCode: left, isKeyDown: true, context: context(panel: true)), .passThrough)
        XCTAssertEqual(router.handle(keyCode: left, isKeyDown: false, context: context(panel: true)), .passThrough)
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testAKeyHeldWhenThePanelOpensStopsThePhoneOnce() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context()),
                       .steer(CGPoint(x: 0, y: 1)))
        // Key repeat after the panel opened: released, then left to the panel.
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(panel: true)), .release)
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(panel: true)), .passThrough)
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: false, context: context(panel: true)), .passThrough)
    }

    func testAKeyReleasedAfterThePanelClosedStillStopsThePhone() {
        var router = JoystickKeyRouter()
        _ = router.handle(keyCode: up, isKeyDown: true, context: context())
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: false, context: context(panel: true)), .release,
                       "the held key's release always reaches the joystick")
        XCTAssertTrue(router.heldKeys.isEmpty)
    }
}

// MARK: - Arrow keys belong to the UI, not the phone (lane L-ui, F-15.4)

/// The app-local monitor used to steer the phone for arrow keys pressed in text fields,
/// with modifiers held, in other windows, or under a modal sheet. Each context flag is
/// a reason the keys are the UI's.
final class JoystickKeyContextTests: XCTestCase {
    private let up: UInt16 = 126
    private let left: UInt16 = 123

    private func context(
        panel: Bool = false,
        textInput: Bool = false,
        modifiers: Bool = false,
        joystickWindow: Bool = true
    ) -> JoystickKeyContext {
        JoystickKeyContext(
            settingsPanelShown: panel,
            firstResponderIsTextInput: textInput,
            hasModifierKeys: modifiers,
            isJoystickWindow: joystickWindow
        )
    }

    func testArrowKeysNeverSteerIntoATextInput() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(textInput: true)),
                       .passThrough, "caret movement in a text field is never stolen")
        XCTAssertEqual(router.handle(keyCode: left, isKeyDown: true, context: context(textInput: true)),
                       .passThrough)
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testArrowKeysNeverSteerWithModifiersHeld() {
        var router = JoystickKeyRouter()
        for flags in [true, true, true] { _ = flags }
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(modifiers: true)),
                       .passThrough, "⌘/⌥/⇧/⌃ + arrow is a shortcut or selection, not steering")
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testArrowKeysNeverSteerOutsideTheJoysticksWindow() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(joystickWindow: false)),
                       .passThrough, "another window, a sheet or a dialog keeps its arrows")
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testAKeyHeldWhenAFocusMovesIntoATextFieldStopsThePhoneOnce() {
        var router = JoystickKeyRouter()
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context()),
                       .steer(CGPoint(x: 0, y: 1)))
        // The user tabs into the latitude field while still holding the key: the phone
        // stops once, then the field's own arrow handling takes over.
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(textInput: true)), .release)
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: true, context: context(textInput: true)), .passThrough)
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: false, context: context(textInput: true)), .passThrough)
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testAKeyReleasedAfterModifiersChangedStillStopsThePhone() {
        var router = JoystickKeyRouter()
        _ = router.handle(keyCode: up, isKeyDown: true, context: context())
        // ⇧ went down between press and release: the release still reaches the joystick.
        XCTAssertEqual(router.handle(keyCode: up, isKeyDown: false, context: context(modifiers: true)), .release)
        XCTAssertTrue(router.heldKeys.isEmpty)
    }

    func testEveryBlockReasonIsHonoredTogether() {
        var router = JoystickKeyRouter()
        let hostile = context(panel: true, textInput: true, modifiers: true, joystickWindow: false)
        XCTAssertEqual(router.handle(keyCode: left, isKeyDown: true, context: hostile), .passThrough)
        XCTAssertEqual(router.handle(keyCode: left, isKeyDown: false, context: hostile), .passThrough)
        XCTAssertTrue(router.heldKeys.isEmpty)
    }
}

/// The window's location and simulation menu shortcuts (⌘L, ⌘K, ⌘R, ⌘Space, ⌘P, ⌘Esc)
/// acted behind the Settings panel.
@MainActor
final class SettingsPanelShortcutTests: XCTestCase {
    func testWindowShortcutsAreOffWhileTheSettingsPanelIsShown() {
        let state = AppState(startBackgroundServices: false)
        XCTAssertTrue(state.acceptsWindowShortcuts)
        state.isSettingsPanelShown = true
        XCTAssertFalse(state.acceptsWindowShortcuts)
        state.isSettingsPanelShown = false
        XCTAssertTrue(state.acceptsWindowShortcuts)
    }
}

/// AUDIT-18 item 1: Location › Set Location… (⌘L) set `showLocationInput`, which nothing read,
/// so the shortcut did nothing. It now asks the window to focus the location search through a
/// request token the window observes; each request is a new value, so a repeated ⌘L is seen.
@MainActor
final class LocationSearchFocusRequestTests: XCTestCase {
    func testARequestAsksTheWindowToFocusTheSearch() {
        let state = AppState(startBackgroundServices: false)
        let before = state.locationSearchFocusRequest
        state.requestLocationSearchFocus()
        XCTAssertNotEqual(state.locationSearchFocusRequest, before)
    }

    func testEveryRepeatedRequestIsANewValue() {
        let state = AppState(startBackgroundServices: false)
        var seen: Set<Int> = [state.locationSearchFocusRequest]
        for _ in 0..<3 {
            state.requestLocationSearchFocus()
            XCTAssertTrue(seen.insert(state.locationSearchFocusRequest).inserted,
                          "A repeated request must change the value the window observes")
        }
    }

    func testARequestBehindTheSettingsPanelDoesNothing() {
        let state = AppState(startBackgroundServices: false)
        let before = state.locationSearchFocusRequest
        state.isSettingsPanelShown = true
        state.requestLocationSearchFocus()
        XCTAssertEqual(state.locationSearchFocusRequest, before)
        state.isSettingsPanelShown = false
        state.requestLocationSearchFocus()
        XCTAssertNotEqual(state.locationSearchFocusRequest, before)
    }

    func testTheMenuItemSendsTheRequestAndTheUnreadFlagIsGone() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        let menu = try XCTUnwrap(app.range(of: "Button(\"Set Location...\")"))
        // PR 23 review (Sourcery 4976769482): the action must be exactly the request, so a
        // branch that skips it fails, and the two modifiers must follow the closure directly.
        let open = try XCTUnwrap(app[menu.upperBound...].firstIndex(of: "{"))
        let close = try XCTUnwrap(app[open...].firstIndex(of: "}"))
        let action = app[app.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(action, "appState.requestLocationSearchFocus()")
        let modifiers = app[app.index(after: close)...].split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")
        XCTAssertEqual(modifiers, ".appShortcut(.setLocation) .disabled(!appState.acceptsWindowShortcuts)")
        XCTAssertFalse(app.contains("showLocationInput"), "The flag nothing read must be gone")
    }
}

/// AUD2-3: Location › Clear Location and ⌘K cleared with no confirmation and no eligibility
/// check; the button asks "Return to real GPS?" and is disabled when nothing may be held.
/// All three now share `canRequestClear` and the one confirmation.
@MainActor
final class ClearRequestTests: XCTestCase {
    private let point = LocationCoordinate(latitude: 35.67620, longitude: 139.65030)
    private let session = LocationSessionIdentity(
        stableDeviceID: "clear-request-device",
        transport: .usb,
        endpointClass: .direct,
        generation: 1
    )

    private func readyState(_ fake: FakeLocationInjector) -> AppState {
        let state = AppState(startBackgroundServices: false, locationInjector: fake)
        state.selectedDevice = Device(id: "clear-request-device", displayName: "Clear Device", connectionType: .usb)
        state.isTunneldRunning = true
        state.activeMode = .teleport
        state.simulationSpeed = .teleport
        state.loadRoute(from: [point])
        state.targetLocation = point
        state.locationSessionCoordinator.select(point, mode: .teleport)
        state.locationSessionCoordinator.connectionReady(session)
        return state
    }

    private func heldState() async -> (AppState, FakeLocationInjector) {
        let fake = FakeLocationInjector()
        let state = readyState(fake)
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session)
        await move.value
        return (state, fake)
    }

    private func clearCalls(_ fake: FakeLocationInjector) async -> Int {
        await fake.calls().filter {
            if case .clear = $0 { return true }
            return false
        }.count
    }

    func testClearRequestWithNothingHeldNeitherAsksNorClears() async {
        let fake = FakeLocationInjector()
        let state = readyState(fake)
        XCTAssertFalse(state.locationPresentation.canClear)
        XCTAssertFalse(state.canRequestClear)
        state.requestClearLocation()
        XCTAssertFalse(state.isClearConfirmationShown)
        let clears = await clearCalls(fake)
        XCTAssertEqual(clears, 0)
    }

    func testClearRequestWhileHeldAsksFirstAndSendsNothing() async {
        let (state, fake) = await heldState()
        XCTAssertTrue(state.locationPresentation.canClear)
        XCTAssertTrue(state.canRequestClear)
        state.requestClearLocation()
        XCTAssertTrue(state.isClearConfirmationShown, "Clear must ask before it returns the phone to real GPS")
        let clears = await clearCalls(fake)
        XCTAssertEqual(clears, 0, "Requesting Clear must not clear before the user confirms")
        XCTAssertEqual(state.currentLocation, point)
    }

    func testClearRequestBehindTheSettingsPanelDoesNothing() async {
        let (state, fake) = await heldState()
        state.isSettingsPanelShown = true
        XCTAssertFalse(state.canRequestClear)
        state.requestClearLocation()
        XCTAssertFalse(state.isClearConfirmationShown)
        let clears = await clearCalls(fake)
        XCTAssertEqual(clears, 0)
        XCTAssertEqual(state.currentLocation, point)
    }

    func testMenuShortcutAndButtonShareOneEligibilityAndConfirmation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("PathChanger/PathChangerApp.swift"), encoding: .utf8)
        let content = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/ContentView.swift"), encoding: .utf8)
        let menu = try XCTUnwrap(app.range(of: "Button(\"Clear Location\")"))
        let menuItem = String(app[menu.lowerBound...].prefix(260))
        XCTAssertTrue(menuItem.contains("appState.requestClearLocation()"), menuItem)
        XCTAssertFalse(menuItem.contains("await appState.clearLocation"), "The menu must not clear without asking")
        XCTAssertTrue(menuItem.contains(".disabled(!appState.canRequestClear)"), menuItem)
        XCTAssertTrue(content.contains("Button { appState.requestClearLocation() }"))
        XCTAssertTrue(content.contains("isPresented: $appState.isClearConfirmationShown"))
        XCTAssertFalse(content.contains("showClearConfirmation"), "One confirmation state, owned by AppState")
    }
}

/// AUD2-2c (owner 2026-12-07): a pick made while the location reads Uncertain must not replace
/// the point recovery reapplies. It is staged: shown on the map, sent only by Move, never by
/// recovery, reconnect or Reapply.
@MainActor
final class UncertainPickTests: XCTestCase {
    private let held = LocationCoordinate(latitude: 35.67620, longitude: 139.65030)
    private let pick = LocationCoordinate(latitude: 35.68000, longitude: 139.70000)
    private let later = LocationCoordinate(latitude: 35.69000, longitude: 139.71000)
    private func session(_ generation: UInt64) -> LocationSessionIdentity {
        LocationSessionIdentity(stableDeviceID: "uncertain-pick-device", transport: .usb,
                                endpointClass: .direct, generation: generation)
    }

    private func uncertainState(lose: Bool = true) async -> AppState {
        let fake = FakeLocationInjector()
        let state = AppState(startBackgroundServices: false, locationInjector: fake)
        state.selectedDevice = Device(id: "uncertain-pick-device", displayName: "Pick Device", connectionType: .usb)
        state.isTunneldRunning = true
        state.activeMode = .teleport
        state.simulationSpeed = .teleport
        state.loadRoute(from: [held])
        state.targetLocation = held
        state.locationSessionCoordinator.select(held, mode: .teleport)
        state.locationSessionCoordinator.connectionReady(session(1))
        let move = Task { await state.startSimulation() }
        await fake.waitUntilApplicationPending()
        await fake.releaseNextApplication(session: session(1))
        await move.value
        if lose { state.locationSessionCoordinator.connectionLost(reason: "test loss") }
        return state
    }

    /// AUD2-2d: the rule holds in every state. A pick made while the location is held, then a
    /// connection loss: recovery reapplies the held point, never the pick.
    func testAPickWhileHeldIsStagedAndRecoveryAfterALossReappliesTheHeldPoint() async throws {
        let state = await uncertainState(lose: false)
        state.stageLocation(pick, for: .teleport)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, held, "a pick must not replace the held record")
        XCTAssertEqual(shown(state), pick)
        state.locationSessionCoordinator.connectionLost(reason: "test loss")
        state.locationSessionCoordinator.connectionReady(session(2))
        XCTAssertEqual(try state.locationSessionCoordinator.beginApplication().coordinate, held,
                       "recovery reapplies what the phone may hold, not the pick")
        XCTAssertEqual(shown(state), pick)
    }

    func testAPickWhileAReplyIsPendingIsStagedAndNeverSentByRecovery() async throws {
        let state = await uncertainState(lose: false)
        state.locationSessionCoordinator.select(later, mode: .teleport)
        let request = try state.locationSessionCoordinator.beginApplication()
        state.stageLocation(pick, for: .teleport)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, later, "the pending request stays the record")
        XCTAssertEqual(shown(state), pick)
        _ = state.locationSessionCoordinator.cancelPendingApplication(requestID: request.id)
        state.locationSessionCoordinator.connectionLost(reason: "test loss")
        state.locationSessionCoordinator.connectionReady(session(2))
        XCTAssertNotEqual(try state.locationSessionCoordinator.beginApplication().coordinate, pick)
        XCTAssertEqual(shown(state), pick)
    }

    private func shown(_ state: AppState) -> LocationCoordinate? {
        LocationStatusPresentation(state: state.locationSessionCoordinator.state, deviceVisible: true).desiredCoordinate
    }

    func testAPickWhileUncertainIsStagedAndRecoveryReappliesTheHeldPoint() async throws {
        let state = await uncertainState()
        guard case .uncertain = state.locationSessionCoordinator.state.application else {
            return XCTFail("expected Uncertain, got \(state.locationSessionCoordinator.state.application)")
        }
        state.stageLocation(pick, for: .teleport)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, held,
                       "a pick must not replace the point recovery reapplies")
        XCTAssertEqual(shown(state), pick, "the pick stays on the map")
        state.locationSessionCoordinator.connectionReady(session(2))
        let reapply = try state.locationSessionCoordinator.beginApplication()
        XCTAssertEqual(reapply.coordinate, held, "reconnect and recovery never send the pick")
        XCTAssertEqual(shown(state), pick)
    }

    func testReapplyKeepsTheStagedPickAndMoveSendsIt() async throws {
        let state = await uncertainState()
        state.stageLocation(pick, for: .teleport)
        state.stageLocation(later, for: .teleport)
        XCTAssertEqual(shown(state), later, "a newer pick replaces the staged one")
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, held)
        state.locationSessionCoordinator.connectionReady(session(2))
        // Reapply location applies the desired point through select (AppState.runReapplyLocation).
        state.locationSessionCoordinator.select(held, mode: .teleport)
        XCTAssertEqual(try state.locationSessionCoordinator.beginApplication().coordinate, held)
        XCTAssertEqual(shown(state), later, "Reapply never discards the staged pick")
        // Move applies the picked target through select (AppState.applyPlannedLocation).
        XCTAssertEqual(state.targetLocation, later)
        state.locationSessionCoordinator.select(later, mode: .teleport)
        XCTAssertNil(state.locationSessionCoordinator.state.stagedPick)
        XCTAssertEqual(state.locationSessionCoordinator.state.desiredLocation, later, "Move sends the staged pick")
    }

    func testPickingTheHeldPointAgainWhileUncertainEndsTheStagedPick() async {
        let state = await uncertainState()
        state.stageLocation(pick, for: .teleport)
        state.stageLocation(held, for: .teleport)
        XCTAssertNil(state.locationSessionCoordinator.state.stagedPick)
        XCTAssertEqual(shown(state), held)
    }
}
