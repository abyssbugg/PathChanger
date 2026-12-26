//
//  MapFollowTests.swift
//  PathChangerTests
//
//  The map follows the spoofed position without changing the user's zoom
//  (PRODUCT_REQUIREMENTS §3.5, owner decision 2026-11-02).
//

import XCTest
import MapKit
import SwiftUI
@testable import PathChanger

final class MapFollowTests: XCTestCase {
    private let visible = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 39.7817, longitude: -89.6501),
        span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.006)
    )

    func testFollowRegionCentersOnThePointAndKeepsTheUsersSpan() {
        let point = CLLocationCoordinate2D(latitude: 39.9000, longitude: -89.7000)

        let region = MapFollow.region(centeredOn: point, keeping: visible)

        XCTAssertEqual(region.center.latitude, point.latitude, accuracy: 1e-12)
        XCTAssertEqual(region.center.longitude, point.longitude, accuracy: 1e-12)
        XCTAssertEqual(region.span.latitudeDelta, visible.span.latitudeDelta, accuracy: 1e-12)
        XCTAssertEqual(region.span.longitudeDelta, visible.span.longitudeDelta, accuracy: 1e-12)
    }

    func testRepeatedFollowNeverDriftsTheZoom() {
        var region = visible
        for step in 1...200 {
            let point = CLLocationCoordinate2D(latitude: 39.7817 + Double(step) * 0.001, longitude: -89.6501)
            region = MapFollow.region(centeredOn: point, keeping: region)
        }
        XCTAssertEqual(region.span.latitudeDelta, visible.span.latitudeDelta, accuracy: 1e-12)
        XCTAssertEqual(region.span.longitudeDelta, visible.span.longitudeDelta, accuracy: 1e-12)
    }

    func testPointInsideTheInnerAreaDoesNotMoveTheCamera() {
        XCTAssertFalse(MapFollow.needsRecentering(visible.center, in: visible))
        // 20% of the span from the centre, inside the middle half on both axes.
        let near = CLLocationCoordinate2D(
            latitude: visible.center.latitude + visible.span.latitudeDelta * 0.2,
            longitude: visible.center.longitude - visible.span.longitudeDelta * 0.2
        )
        XCTAssertFalse(MapFollow.needsRecentering(near, in: visible))
    }

    func testPointLeavingTheInnerAreaMovesTheCamera() {
        let northEdge = CLLocationCoordinate2D(
            latitude: visible.center.latitude + visible.span.latitudeDelta * 0.3,
            longitude: visible.center.longitude
        )
        let westEdge = CLLocationCoordinate2D(
            latitude: visible.center.latitude,
            longitude: visible.center.longitude - visible.span.longitudeDelta * 0.3
        )
        let elsewhere = CLLocationCoordinate2D(latitude: 6.4474, longitude: 3.3903)

        XCTAssertTrue(MapFollow.needsRecentering(northEdge, in: visible))
        XCTAssertTrue(MapFollow.needsRecentering(westEdge, in: visible))
        XCTAssertTrue(MapFollow.needsRecentering(elsewhere, in: visible))
    }

    func testLongitudeDistanceWrapsAcrossTheAntimeridian() {
        let dateLine = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: -16.5, longitude: 179.99),
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        )
        let acrossTheLine = CLLocationCoordinate2D(latitude: -16.5, longitude: -179.99)

        XCTAssertFalse(MapFollow.needsRecentering(acrossTheLine, in: dateLine), "0.02° east, not 359.98° west")
    }

    func testUnusableVisibleRegionAlwaysRecenters() {
        let empty = MKCoordinateRegion(center: visible.center, span: MKCoordinateSpan(latitudeDelta: 0, longitudeDelta: 0))
        XCTAssertTrue(MapFollow.needsRecentering(visible.center, in: empty))
    }

    func testUnusableSpanFallsBackToTheDefaultSpan() {
        let empty = MKCoordinateRegion(center: visible.center, span: MKCoordinateSpan(latitudeDelta: 0, longitudeDelta: .nan))

        let region = MapFollow.region(centeredOn: visible.center, keeping: empty)

        XCTAssertEqual(region.span.latitudeDelta, MapFollow.defaultSpan.latitudeDelta, accuracy: 1e-12)
        XCTAssertEqual(region.span.longitudeDelta, MapFollow.defaultSpan.longitudeDelta, accuracy: 1e-12)
    }
}

// MARK: - Camera preservation (MapKit Phase 1, 2026-11-06)

/// A recenter or zoom must keep the camera's distance, heading and pitch; only the
/// requested part changes. The distance bounds mirror `MapZoom`'s span clamps.
final class MapCameraStateTests: XCTestCase {
    private let center = CLLocationCoordinate2D(latitude: 6.4527, longitude: 3.3958)
    private let lagos = CLLocationCoordinate2D(latitude: 6.4474, longitude: 3.3903)
    private let pitched = MapCameraState(
        centerCoordinate: CLLocationCoordinate2D(latitude: 6.4527, longitude: 3.3958),
        distance: 1_500, heading: 42, pitch: 55
    )

    func testMovedToANewCenterKeepsDistanceHeadingAndPitch() {
        let moved = pitched.moved(to: lagos)

        XCTAssertEqual(moved.centerCoordinate.latitude, lagos.latitude, accuracy: 1e-12)
        XCTAssertEqual(moved.centerCoordinate.longitude, lagos.longitude, accuracy: 1e-12)
        XCTAssertEqual(moved.distance, 1_500, accuracy: 1e-9)
        XCTAssertEqual(moved.heading, 42, accuracy: 1e-9)
        XCTAssertEqual(moved.pitch, 55, accuracy: 1e-9)
    }

    func testZoomedInShrinksTheDistanceByTheFactor() {
        // The same factor direction as MapZoom: below 1 zooms in.
        let zoomed = pitched.zoomed(byFactor: 0.8)

        XCTAssertEqual(zoomed.distance, 1_200, accuracy: 1e-9)
        XCTAssertEqual(zoomed.heading, 42, accuracy: 1e-9)
        XCTAssertEqual(zoomed.pitch, 55, accuracy: 1e-9)
        XCTAssertEqual(zoomed.centerCoordinate.latitude, pitched.centerCoordinate.latitude, accuracy: 1e-12)
    }

    func testZoomedOutGrowsTheDistanceByTheFactor() {
        let zoomed = pitched.zoomed(byFactor: 1.25)

        XCTAssertEqual(zoomed.distance, 1_875, accuracy: 1e-9)
    }

    func testZoomClampsAtTheMinimumDistance() {
        let close = MapCameraState(centerCoordinate: center, distance: 90, heading: 0, pitch: 30)

        XCTAssertEqual(close.zoomed(byFactor: 0.5).distance, MapCameraState.minDistance, accuracy: 1e-6)
    }

    func testZoomClampsAtTheMaximumDistance() {
        let far = MapCameraState(centerCoordinate: center, distance: 8_000_000, heading: 0, pitch: 30)

        XCTAssertEqual(far.zoomed(byFactor: 10).distance, MapCameraState.maxDistance, accuracy: 1e-6)
    }

    func testAFlatNorthUpCameraIsEffectivelyFlat() {
        let flat = MapCameraState(centerCoordinate: center, distance: 1_500)
        XCTAssertTrue(flat.isEffectivelyFlat, "the region path already produces this camera, so it is used")
        // Below the half-degree tolerances counts as flat too.
        let nearlyFlat = MapCameraState(centerCoordinate: center, distance: 1_500, heading: 0.3, pitch: 0.2)
        XCTAssertTrue(nearlyFlat.isEffectivelyFlat)
    }

    func testAPitchedOrRotatedCameraIsNotFlat() {
        XCTAssertFalse(pitched.isEffectivelyFlat)
        let rotatedOnly = MapCameraState(centerCoordinate: center, distance: 1_500, heading: 90, pitch: 0)
        XCTAssertFalse(rotatedOnly.isEffectivelyFlat)
    }

    func testReadsAllFourFactsFromAMapCamera() {
        let camera = MapCamera(centerCoordinate: center, distance: 2_500, heading: 130, pitch: 45)

        let state = MapCameraState(camera)

        XCTAssertEqual(state, MapCameraState(centerCoordinate: center, distance: 2_500, heading: 130, pitch: 45))
    }

    func testCameraPositionCarriesTheCamera() {
        let position = pitched.cameraPosition

        XCTAssertEqual(position.camera?.distance ?? 0, 1_500, accuracy: 1e-9)
        XCTAssertEqual(position.camera?.heading ?? -1, 42, accuracy: 1e-9)
        XCTAssertEqual(position.camera?.pitch ?? -1, 55, accuracy: 1e-9)
    }
}

// MARK: - Follow mode transitions (MapKit Phase 1, 2026-11-06)

final class MapFollowModeTests: XCTestCase {
    func testUserMovingTheCameraPausesFollowing() {
        XCTAssertEqual(MapFollowMode.following.afterUserMovedCamera(), .pausedByUser)
    }

    func testUserMovingTheCameraLeavesPausedAndOffAlone() {
        XCTAssertEqual(MapFollowMode.pausedByUser.afterUserMovedCamera(), .pausedByUser)
        XCTAssertEqual(MapFollowMode.off.afterUserMovedCamera(), .off)
    }

    func testOnlyFollowingActs() {
        XCTAssertTrue(MapFollowMode.following.isFollowing)
        XCTAssertFalse(MapFollowMode.pausedByUser.isFollowing)
        XCTAssertFalse(MapFollowMode.off.isFollowing)
    }

    func testTheCenterButtonAlwaysResumesFollowing() {
        XCTAssertEqual(MapFollowMode.off.afterCenterPressed, .following)
        XCTAssertEqual(MapFollowMode.pausedByUser.afterCenterPressed, .following)
        XCTAssertEqual(MapFollowMode.following.afterCenterPressed, .following)
    }
}

// MARK: - Map layer configuration (MapKit Phase 1, 2026-11-06)

/// The layers on top of the base style: realistic elevation, traffic and places, plus
/// the persisted base style. Preference round trips use isolated suites only; the
/// user's real preferences are never touched.
final class MapLayerConfigurationTests: XCTestCase {
    /// One fixed suite for every run: a UUID name created a plist per run (932 stray
    /// files once accumulated that way). The suite is cleared before and after each
    /// test, so values never leak between tests and no file survives the run.
    private static let suiteName = "com.pathchanger.tests.maplayer"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        // One creation; removing the persistent domain clears the values in place, so
        // the suite is empty for the test and deleted after it.
        defaults = UserDefaults(suiteName: Self.suiteName)
        defaults.removePersistentDomain(forName: Self.suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suiteName)
        defaults = nil
        super.tearDown()
    }

    func testDefaultsAreFlatWithoutTrafficAndWithPlaces() {
        XCTAssertEqual(MapLayerConfiguration.read(from: defaults), MapLayerConfiguration.default)
        XCTAssertEqual(MapLayerConfiguration.default, MapLayerConfiguration(elevation3D: false, showsTraffic: false, showsPlaces: true))
    }

    func testWriteThenReadRoundTrips() {
        let config = MapLayerConfiguration(elevation3D: true, showsTraffic: true, showsPlaces: false)

        config.write(to: defaults)

        XCTAssertEqual(MapLayerConfiguration.read(from: defaults), config)
    }

    func testFlatStandardKeepsTheExistingMutedLook() {
        let recipe = MapLayerConfiguration.default.styleRecipe(for: .standard)

        XCTAssertEqual(recipe, MapStyleRecipe(base: .standard, elevationIsRealistic: false, showsPlaces: true, showsTraffic: false))
    }

    func testStandard3DUsesRealisticElevation() {
        let recipe = MapLayerConfiguration(elevation3D: true, showsTraffic: false, showsPlaces: true).styleRecipe(for: .standard)

        XCTAssertTrue(recipe.elevationIsRealistic)
        XCTAssertFalse(recipe.showsTraffic)
    }

    func testStandardCarriesTrafficAndCanHidePlaces() {
        let recipe = MapLayerConfiguration(elevation3D: false, showsTraffic: true, showsPlaces: false).styleRecipe(for: .standard)

        XCTAssertTrue(recipe.showsTraffic)
        XCTAssertFalse(recipe.showsPlaces)
        XCTAssertFalse(recipe.elevationIsRealistic)
    }

    func testHybridCarriesTheSameLayerOptions() {
        let config = MapLayerConfiguration(elevation3D: true, showsTraffic: true, showsPlaces: true)

        XCTAssertEqual(config.styleRecipe(for: .hybrid), MapStyleRecipe(base: .hybrid, elevationIsRealistic: true, showsPlaces: true, showsTraffic: true))
        XCTAssertEqual(MapLayerConfiguration.default.styleRecipe(for: .hybrid), MapStyleRecipe(base: .hybrid, elevationIsRealistic: false, showsPlaces: true, showsTraffic: false))
    }

    func testSatelliteDropsTrafficAndPlacesStructurally() {
        // Imagery has no traffic or place parameters; the recipe records them as off
        // so the on-map controls can show them as unavailable for Satellite.
        let eager = MapLayerConfiguration(elevation3D: true, showsTraffic: true, showsPlaces: true)

        XCTAssertEqual(eager.styleRecipe(for: .satellite), MapStyleRecipe(base: .satellite, elevationIsRealistic: true, showsPlaces: false, showsTraffic: false))
        _ = eager.mapStyle(for: .satellite) // smoke only: the imagery style still builds; MapStyle is not Equatable
    }

    func testTheRecipeProducesTheMatchingMapKitStyle() {
        // The one place recipe decisions become a MapStyle; MapStyle is not Equatable,
        // so this asserts the call compiles and returns (content is pinned by the recipe tests).
        let style = MapLayerConfiguration(elevation3D: true, showsTraffic: true, showsPlaces: false).mapStyle(for: .standard)
        _ = style
        let hybrid = MapLayerConfiguration.default.mapStyle(for: .hybrid)
        _ = hybrid
    }

    func testTrafficAndPlacesSupportFollowTheBaseStyle() {
        XCTAssertTrue(MapLayerConfiguration.supportsTraffic(.standard))
        XCTAssertTrue(MapLayerConfiguration.supportsTraffic(.hybrid))
        XCTAssertFalse(MapLayerConfiguration.supportsTraffic(.satellite))
        XCTAssertTrue(MapLayerConfiguration.supportsPlaces(.standard))
        XCTAssertTrue(MapLayerConfiguration.supportsPlaces(.hybrid))
        XCTAssertFalse(MapLayerConfiguration.supportsPlaces(.satellite))
    }

    func testBaseStyleRoundTrips() {
        MapLayerConfiguration.writeBaseStyle(.hybrid, to: defaults)
        XCTAssertEqual(MapLayerConfiguration.readBaseStyle(from: defaults), .hybrid)

        MapLayerConfiguration.writeBaseStyle(.standard, to: defaults)
        XCTAssertEqual(MapLayerConfiguration.readBaseStyle(from: defaults), .standard)
    }

    func testMissingOrUnknownBaseStyleReadsAsNil() {
        XCTAssertNil(MapLayerConfiguration.readBaseStyle(from: defaults), "nothing stored yet")

        defaults.set("Landscape", forKey: MapLayerConfiguration.baseStyleKey)
        XCTAssertNil(MapLayerConfiguration.readBaseStyle(from: defaults), "an unknown value is not a style")
    }

    /// Audit finding 1 (2026-11-07): the view's base-style read and write must go through
    /// the application's shared preference store, never `UserDefaults.standard`.
    /// The temporary once-per-launch base-style synchronization was removed on
    /// 2026-11-07: every consumer now reads and writes the persisted key directly —
    /// ContentView and the unified Settings panel through `@AppStorage`, the on-map
    /// menu through ContentView's binding — so the view carries no second write path.
    func testTheBaseStyleHasNoSecondWritePathInTheView() throws {
        let source = try Self.viewSource("PathChanger/UI/SimulationView.swift")

        // The helper definitions remain in this file; their call sites must not.
        XCTAssertFalse(source.contains("readBaseStyle(from:"), "the launch sync is gone")
        XCTAssertFalse(source.contains("writeBaseStyle(newStyle,"), "the redundant style write is gone")
        XCTAssertFalse(source.contains("didSyncBaseStyleThisLaunch"), "the sync flag is gone")
        XCTAssertFalse(source.contains("onChange(of: mapStyle)"), "no second write path on style changes")

        let contentView = try Self.viewSource("PathChanger/UI/ContentView.swift")
        XCTAssertTrue(
            contentView.contains("@AppStorage(MapLayerConfiguration.baseStyleKey)"),
            "ContentView adopts the persisted base style as the single source of truth"
        )
        let settings = try Self.viewSource("PathChanger/UI/OrganicSettingsSheet.swift")
        XCTAssertTrue(
            settings.contains("@AppStorage(MapLayerConfiguration.baseStyleKey)"),
            "the unified Settings panel reads the same persisted key"
        )
    }

    func testBaseStyleRoundTripLeavesTheStandardDomainUntouched() {
        let before = UserDefaults.standard.string(forKey: MapLayerConfiguration.baseStyleKey)

        MapLayerConfiguration.writeBaseStyle(.hybrid, to: defaults)
        XCTAssertEqual(MapLayerConfiguration.readBaseStyle(from: defaults), .hybrid)

        XCTAssertEqual(UserDefaults.standard.string(forKey: MapLayerConfiguration.baseStyleKey), before,
                       "the injected suite carries the value; the app's own domain stays untouched")
    }

    fileprivate static func viewSource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }
}

/// Audit finding 3 (2026-11-07): follow-state reconciliation is separated from the
/// once-per-launch style synchronization. The persisted preference forces Off and
/// resumes Following; a manual pause survives a reappearance while the preference
/// stays on; and a staged or selected point never moves the camera while follow is
/// Paused or Off (the only camera mover, `follow(_:animated:)`, is mode-guarded).
final class MapFollowReconcileTests: XCTestCase {
    func testThePreferenceForcesFollowOff() {
        XCTAssertEqual(MapFollowMode.following.reconciledWithPreference(false), .off)
        XCTAssertEqual(MapFollowMode.pausedByUser.reconciledWithPreference(false), .off)
        XCTAssertEqual(MapFollowMode.off.reconciledWithPreference(false), .off)
    }

    func testTurningThePreferenceBackOnResumesFollowingFromOff() {
        XCTAssertEqual(MapFollowMode.off.reconciledWithPreference(true), .following)
    }

    func testAManualPauseSurvivesAReappearanceWhileThePreferenceStaysOn() {
        XCTAssertEqual(MapFollowMode.pausedByUser.reconciledWithPreference(true), .pausedByUser)
    }

    func testFollowingStaysFollowingWhileThePreferenceIsOn() {
        XCTAssertEqual(MapFollowMode.following.reconciledWithPreference(true), .following)
    }

    /// The reconciliation is the view's own follow wiring, and staging a point cannot
    /// recenter while Paused or Off because the mover is guarded by `isFollowing`.
    func testTheViewReconcilesOnAppearAndGuardsItsCameraMover() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/SimulationView.swift")

        XCTAssertTrue(source.contains("setFollowMode(followMode.reconciledWithPreference(keepCentered))"),
                      "every appearance reconciles the follow state with the preference")
        XCTAssertTrue(source.contains("followMode.isFollowing else { return }"),
                      "the camera mover refuses to act while follow is Paused or Off")
    }
}

/// Settings observes the map's follow state through one shared publisher (map Settings
/// integration, 2026-11-07). The initial state is asserted on a fresh instance, and the
/// shared singleton is captured before and restored after each test (review finding R1,
/// 2026-11-07): the hosted app's map writes the shared status, so these tests must
/// neither depend on its state nor leave their own behind.
@MainActor
final class MapFollowStatusTests: XCTestCase {
    private var sharedModeBefore: MapFollowMode?

    override func setUp() {
        super.setUp()
        sharedModeBefore = MapFollowStatus.shared.mode
    }

    override func tearDown() {
        if let sharedModeBefore {
            MapFollowStatus.shared.update(sharedModeBefore)
        }
        sharedModeBefore = nil
        super.tearDown()
    }

    func testAFreshStatusStartsFollowing() {
        XCTAssertEqual(MapFollowStatus().mode, .following)
    }

    func testUpdateChangesThePublishedMode() {
        MapFollowStatus.shared.update(.pausedByUser)
        XCTAssertEqual(MapFollowStatus.shared.mode, .pausedByUser)

        MapFollowStatus.shared.update(.off)
        XCTAssertEqual(MapFollowStatus.shared.mode, .off)

        MapFollowStatus.shared.update(.following)
        XCTAssertEqual(MapFollowStatus.shared.mode, .following)
    }

    func testUpdatePublishes() {
        var published = 0
        let cancellable = MapFollowStatus.shared.objectWillChange.sink { published += 1 }

        MapFollowStatus.shared.update(.pausedByUser)
        MapFollowStatus.shared.update(.following)

        XCTAssertEqual(published, 2, "every update reaches observers")
        cancellable.cancel()
    }

    /// The view's internal follow state is written in exactly one place, which also
    /// feeds the shared status: two writers could desync them.
    func testTheViewWritesItsFollowStateThroughOneChokePoint() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/SimulationView.swift")

        XCTAssertEqual(source.components(separatedBy: "followMode = ").count - 1, 1,
                       "followMode must be assigned only inside the shared-status setter")
        XCTAssertTrue(source.contains("MapFollowStatus.shared.update(mode)"),
                      "the setter feeds the shared status Settings observes")
        XCTAssertTrue(source.contains("setFollowMode(followMode.reconciledWithPreference(keepCentered))"),
                      "appearance reconciles through the setter")
        XCTAssertTrue(source.contains("setFollowMode(followMode.afterUserMovedCamera())"),
                      "a user drag publishes Paused by User")
        XCTAssertTrue(source.contains("setFollowMode(followMode.afterCenterPressed)"),
                      "the center button publishes Following")
        XCTAssertTrue(source.contains("setFollowMode(on ? .following : .off)"),
                      "disabling centering publishes Off")
    }
}

// MARK: - 3D / 2D camera toggle, Apple Maps-style Map Modes & Look Around

final class Map3DCameraToggleTests: XCTestCase {
    private let region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 36.3884, longitude: -86.4467),
        span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
    )

    func testToggling3DFromFlatCameraEntersDefault3DPitchKeepingCenterDistanceAndHeading() {
        let flat = MapCameraState(centerCoordinate: region.center, distance: 1_800, heading: 75, pitch: 0)
        let toggled = MapCameraState.toggled3D(from: flat, fallbackRegion: region)

        XCTAssertTrue(toggled.is3DPitched)
        XCTAssertEqual(toggled.pitch, MapCameraState.default3DPitch, accuracy: 1e-9)
        XCTAssertEqual(toggled.distance, 1_800, accuracy: 1e-9)
        XCTAssertEqual(toggled.heading, 75, accuracy: 1e-9)
        XCTAssertEqual(toggled.centerCoordinate.latitude, region.center.latitude, accuracy: 1e-9)
        XCTAssertEqual(toggled.centerCoordinate.longitude, region.center.longitude, accuracy: 1e-9)
    }

    func testToggling3DFromPitchedCameraFlattensToZeroPitchKeepingCenterDistanceAndHeading() {
        let pitched = MapCameraState(centerCoordinate: region.center, distance: 1_800, heading: 75, pitch: 45)
        let toggled = MapCameraState.toggled3D(from: pitched, fallbackRegion: region)

        XCTAssertFalse(toggled.is3DPitched)
        XCTAssertEqual(toggled.pitch, 0, accuracy: 1e-9)
        XCTAssertEqual(toggled.distance, 1_800, accuracy: 1e-9)
        XCTAssertEqual(toggled.heading, 75, accuracy: 1e-9)
    }

    func testToggling3DWithoutLastKnownCameraDerivesClampedDistanceFromRegion() {
        let toggled = MapCameraState.toggled3D(from: nil, fallbackRegion: region)

        XCTAssertTrue(toggled.is3DPitched)
        XCTAssertEqual(toggled.pitch, MapCameraState.default3DPitch, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(toggled.distance, MapCameraState.minDistance)
        XCTAssertLessThanOrEqual(toggled.distance, MapCameraState.maxDistance)
        XCTAssertEqual(toggled.centerCoordinate.latitude, region.center.latitude, accuracy: 1e-9)
    }

    func testToggling3DGuardsNonFiniteCameraAndSpanAndUsesFiveDegreeThreshold() {
        XCTAssertFalse(MapCameraState(centerCoordinate: region.center, distance: 1_000, heading: 0, pitch: 4.9).is3DPitched)
        XCTAssertTrue(MapCameraState(centerCoordinate: region.center, distance: 1_000, heading: 0, pitch: 5.0).is3DPitched)
        XCTAssertFalse(MapCameraState(centerCoordinate: region.center, distance: 1_000, heading: 0, pitch: .nan).is3DPitched)

        let badCamera = MapCameraState(centerCoordinate: region.center, distance: .nan, heading: .infinity, pitch: 0)
        let badSpanRegion = MKCoordinateRegion(
            center: region.center,
            span: MKCoordinateSpan(latitudeDelta: -1, longitudeDelta: .nan)
        )
        let sanitized = MapCameraState.toggled3D(from: badCamera, fallbackRegion: badSpanRegion)
        XCTAssertTrue(sanitized.distance.isFinite && sanitized.distance >= MapCameraState.minDistance)
        XCTAssertEqual(sanitized.heading, 0, accuracy: 1e-9)
        XCTAssertEqual(sanitized.pitch, MapCameraState.default3DPitch, accuracy: 1e-9)
    }
}

final class MapModePresetTests: XCTestCase {
    func testActivePresetDerivesExploreDrivingAndSatelliteFromStyleAndTraffic() {
        XCTAssertEqual(MapModePreset.active(style: .standard, showsTraffic: false), .explore)
        XCTAssertEqual(MapModePreset.active(style: .standard, showsTraffic: true), .driving)
        XCTAssertEqual(MapModePreset.active(style: .satellite, showsTraffic: false), .satellite)
        XCTAssertEqual(MapModePreset.active(style: .hybrid, showsTraffic: true), .satellite)
    }

    func testApplyingPresetsMapsCleanlyAndPreservesExistingSatelliteOrHybrid() {
        var style: MapStyleType = .standard
        var traffic = false

        MapModePreset.driving.apply(style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .standard)
        XCTAssertTrue(traffic)

        MapModePreset.explore.apply(style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .standard)
        XCTAssertFalse(traffic)

        MapModePreset.satellite.apply(style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .hybrid, "Switching from Standard to Satellite defaults to Hybrid with Labels")

        // Clicking Satellite again while already Hybrid or Imagery preserves the chosen variant.
        MapModePreset.satellite.apply(style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .hybrid)
        style = .satellite
        MapModePreset.satellite.apply(style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .satellite)
    }

    func testSatelliteLabelsToggleSwitchesHybridAndImageryWithoutClobberingStandard() {
        var style: MapStyleType = .satellite
        XCTAssertFalse(MapModePreset.satelliteLabelsEnabled(style: style))

        MapModePreset.setSatelliteLabelsEnabled(true, style: &style)
        XCTAssertEqual(style, .hybrid)
        XCTAssertTrue(MapModePreset.satelliteLabelsEnabled(style: style))

        MapModePreset.setSatelliteLabelsEnabled(false, style: &style)
        XCTAssertEqual(style, .satellite)

        style = .standard
        MapModePreset.setSatelliteLabelsEnabled(false, style: &style)
        XCTAssertEqual(style, .standard, "Satellite label helper never mutates Standard")
    }
}

@MainActor
final class LookAroundControllerTests: XCTestCase {
    private actor ScriptedLookAroundFetcher: LookAroundSceneFetching {
        private var handlers: [(LocationCoordinate) async throws -> MKLookAroundScene?] = []
        private(set) var requestedCoordinates: [LocationCoordinate] = []
        private(set) var completedFetches = 0

        func enqueue(_ handler: @escaping (LocationCoordinate) async throws -> MKLookAroundScene?) {
            handlers.append(handler)
        }

        func fetchScene(at coordinate: LocationCoordinate) async throws -> MKLookAroundScene? {
            requestedCoordinates.append(coordinate)
            defer { completedFetches += 1 }
            guard !handlers.isEmpty else { return nil }
            let next = handlers.removeFirst()
            return try await next(coordinate)
        }
    }

    private let firstPoint = LocationCoordinate(latitude: 37.7749, longitude: -122.4194)
    private let secondPoint = LocationCoordinate(latitude: 36.3884, longitude: -86.4467)

    func testTargetCoordinatePrefersAppliedThenDesiredThenRegionCenter() {
        let center = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        XCTAssertEqual(
            LookAroundController.targetCoordinate(applied: firstPoint, desired: secondPoint, regionCenter: center),
            firstPoint
        )
        XCTAssertEqual(
            LookAroundController.targetCoordinate(applied: nil, desired: secondPoint, regionCenter: center),
            secondPoint
        )
        let fallback = LookAroundController.targetCoordinate(applied: nil, desired: nil, regionCenter: center)
        XCTAssertEqual(fallback.latitude, center.latitude, accuracy: 1e-9)
        XCTAssertEqual(fallback.longitude, center.longitude, accuracy: 1e-9)
    }

    func testUnavailableErrorStaleRequestAndDismissCancellationAreHonest() async throws {
        let fetcher = ScriptedLookAroundFetcher()
        let controller = LookAroundController(fetcher: fetcher)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.phase.isVisible)
        XCTAssertNil(controller.phase.activeCoordinate)

        // Invalid coordinate resolves immediately to unavailable without calling fetcher.
        let invalid = LocationCoordinate(latitude: 200, longitude: 0)
        controller.requestLookAround(at: invalid)
        XCTAssertEqual(controller.phase, .unavailable(invalid))
        let callsAfterInvalid = await fetcher.requestedCoordinates.count
        XCTAssertEqual(callsAfterInvalid, 0)

        // Nil scene -> honest unavailable state
        await fetcher.enqueue { _ in nil }
        controller.requestLookAround(at: firstPoint)
        try await waitUntil("unavailable") { controller.phase == .unavailable(self.firstPoint) }
        XCTAssertTrue(controller.phase.isVisible)
        XCTAssertNil(controller.phase.activeCoordinate)
        controller.toggleExpanded()
        XCTAssertFalse(controller.isExpanded, "cannot expand when no scene is available")

        // Thrown error -> honest failed state
        struct DummyLookupError: LocalizedError { var errorDescription: String? { "Network offline" } }
        await fetcher.enqueue { _ in throw DummyLookupError() }
        controller.requestLookAround(at: secondPoint)
        try await waitUntil("failed") {
            if case .failed(let coord, let message) = controller.phase {
                return coord == self.secondPoint && message.contains("Network offline")
            }
            return false
        }

        // Rapid second request cancels/supersedes first slow request so stale completion never wins.
        let gate = ReconnectTestGate()
        let beforeStale = await fetcher.requestedCoordinates.count
        let completedBeforeStale = await fetcher.completedFetches
        await fetcher.enqueue { _ in
            await gate.wait()
            throw DummyLookupError()
        }
        await fetcher.enqueue { _ in nil }
        controller.requestLookAround(at: firstPoint)
        XCTAssertTrue(controller.phase.isLoading)
        XCTAssertEqual(controller.phase.activeCoordinate, firstPoint)
        try await waitUntil("first request reaches fetcher") { await fetcher.requestedCoordinates.count == beforeStale + 1 }
        controller.requestLookAround(at: secondPoint)
        try await waitUntil("second request completes") { controller.phase == .unavailable(self.secondPoint) }
        await gate.open()
        try await waitUntil("released first fetch completes") { await fetcher.completedFetches == completedBeforeStale + 2 }
        await Task.yield()
        XCTAssertEqual(controller.phase, .unavailable(secondPoint), "stale first request must not overwrite second")

        // Dismiss while a request is in flight stays idle even after the slow request resolves.
        let dismissGate = ReconnectTestGate()
        let beforeDismiss = await fetcher.requestedCoordinates.count
        let completedBeforeDismiss = await fetcher.completedFetches
        await fetcher.enqueue { _ in
            await dismissGate.wait()
            throw DummyLookupError()
        }
        controller.requestLookAround(at: firstPoint)
        try await waitUntil("dismissed request reaches fetcher") { await fetcher.requestedCoordinates.count == beforeDismiss + 1 }
        controller.dismiss()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.isExpanded)
        await dismissGate.open()
        try await waitUntil("released dismissed fetch completes") { await fetcher.completedFetches == completedBeforeDismiss + 1 }
        await Task.yield()
        XCTAssertEqual(controller.phase, .idle, "late completion after dismiss must stay idle")
    }

    func testSimulationMapCanvasRendersSingleLookAroundPin() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/SimulationView.swift")
        XCTAssertEqual(source.components(separatedBy: "LookAroundMapPinView()").count - 1, 1,
                       "Look Around annotation pin must appear exactly once in SimulationMapCanvas")
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            if Date() > deadline { XCTFail("Timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
