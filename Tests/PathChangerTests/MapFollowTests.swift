//
//  MapFollowTests.swift
//  PathChangerTests
//
//  The map follows the spoofed position without changing the user's zoom
//  (PRODUCT_REQUIREMENTS §3.5, owner decision 2026-11-02).
//

import XCTest
import MapKit
import os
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

    func testSettingsAndMapModesPopoverShareUnifiedPresetAndLayerModel() throws {
        let settings = try MapLayerConfigurationTests.viewSource("PathChanger/UI/OrganicSettingsSheet.swift")
        let popover = try MapLayerConfigurationTests.viewSource("PathChanger/UI/MapLookAroundAndModes.swift")
        XCTAssertTrue(settings.contains("MapModePreset.allCases"),
                      "Settings must present the same Explore / Driving / Satellite presets as the on-map Map Modes popover")
        XCTAssertTrue(settings.contains("Self.applyMapPreset(preset, style: &style, showsTraffic: &traffic)"),
                      "Settings preset selection must route through OrganicSettingsSheet.applyMapPreset")
        XCTAssertTrue(settings.contains("MapModePreset.satelliteLabelsEnabled"),
                      "Settings must expose the same Satellite Labels toggle as the on-map Map Modes popover")
        XCTAssertFalse(settings.contains("Keep location centred"),
                       "Settings and Map Modes popover should use consistent spelling ('Keep location centered')")
        XCTAssertTrue(popover.contains("Keep location centered"),
                      "Map Modes popover should use the same 'Keep location centered' label as Settings")
        XCTAssertEqual(
            OrganicSettingsSheet.layerAvailabilityNote(for: .satellite),
            MapLayerConfiguration.satelliteLayerUnavailableNote,
            "Settings and Map Modes popover must share the exact same Satellite layer note"
        )

        // Exercise Settings preset selection across Explore, Driving, and Satellite.
        var style: MapStyleType = .standard
        var traffic = false
        OrganicSettingsSheet.applyMapPreset(.driving, style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .standard)
        XCTAssertTrue(traffic)
        OrganicSettingsSheet.applyMapPreset(.satellite, style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .hybrid, "Satellite defaults to hybrid imagery with Labels on")
        XCTAssertTrue(traffic)
        OrganicSettingsSheet.applyMapPreset(.explore, style: &style, showsTraffic: &traffic)
        XCTAssertEqual(style, .standard)
        XCTAssertFalse(traffic)
    }

    func testCenterOnDeviceUpdatesCurrentRegionForPitchedCameraBeforeLookAround() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/SimulationView.swift")
        let start = try XCTUnwrap(source.range(of: "private func centerOnDevice()"))
        let end = try XCTUnwrap(source.range(of: "private func handleMapTap(", range: start.upperBound..<source.endIndex))
        let body = String(source[start.lowerBound..<end.lowerBound])
        let regionUpdate = try XCTUnwrap(body.range(of: "currentRegion = region"))
        let pitchedBranch = try XCTUnwrap(body.range(of: "if let camera = lastKnownCamera, !camera.isEffectivelyFlat"))
        XCTAssertLessThan(regionUpdate.lowerBound, pitchedBranch.lowerBound,
                          "centerOnDevice() must update currentRegion before branching on pitched camera so Look Around sees the centered viewport")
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

    func testTargetCoordinateUsesPinWhenVisibleOtherwiseMapCenter() {
        let center = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        let londonRegion = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
        )
        let sfRegion = MKCoordinateRegion(
            center: firstPoint.clLocationCoordinate2D,
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
        )
        let tnRegion = MKCoordinateRegion(
            center: secondPoint.clLocationCoordinate2D,
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
        )
        // Pin inside visible map region -> prefer applied, then desired.
        XCTAssertEqual(
            LookAroundController.targetCoordinate(applied: firstPoint, desired: secondPoint, visibleRegion: sfRegion),
            firstPoint
        )
        XCTAssertEqual(
            LookAroundController.targetCoordinate(applied: nil, desired: secondPoint, visibleRegion: tnRegion),
            secondPoint
        )
        // User panned away from pin to London -> query London (visibleRegion.center), not off-screen pin.
        let panned = LookAroundController.targetCoordinate(applied: firstPoint, desired: secondPoint, visibleRegion: londonRegion)
        XCTAssertEqual(panned.latitude, center.latitude, accuracy: 1e-9)
        XCTAssertEqual(panned.longitude, center.longitude, accuracy: 1e-9)
        // Pin strictly outside viewport (> half-span) must NOT be treated as visible.
        let justOutside = LocationCoordinate(latitude: center.latitude + 0.026, longitude: center.longitude)
        let outsideTarget = LookAroundController.targetCoordinate(applied: justOutside, desired: nil, visibleRegion: londonRegion)
        XCTAssertEqual(outsideTarget.latitude, center.latitude, accuracy: 1e-9)
        // Antimeridian crossing: pin at -179.99 is visible when region centers on +179.99 with span 0.1.
        let datelineRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 0, longitude: 179.99),
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        )
        let acrossDateline = LocationCoordinate(latitude: 0, longitude: -179.99)
        XCTAssertEqual(
            LookAroundController.targetCoordinate(applied: acrossDateline, desired: nil, visibleRegion: datelineRegion),
            acrossDateline
        )
        // Non-finite region span degrades cleanly to region center.
        let badRegion = MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: .nan, longitudeDelta: 0.05))
        let badTarget = LookAroundController.targetCoordinate(applied: firstPoint, desired: nil, visibleRegion: badRegion)
        XCTAssertEqual(badTarget.latitude, center.latitude, accuracy: 1e-9)
    }

    func testNearbySearchRingProbesNearbyStreetWhenExactPointReturnsNil() async throws {
        // Exact coordinate returns nil; nearby 45 m ring offsets must be probed so off-road
        // building/house coordinates snap to the nearest Apple Look Around street.
        let rings = LookAroundNearbySearch.probeRings(around: secondPoint)
        XCTAssertEqual(rings.count, 3, "three bounded expanding rings (45m, 90m, 160m)")
        XCTAssertTrue(rings.allSatisfy { $0.count == 4 }, "four directional probes per ring")
        for (ringIndex, expectedMeters) in [45.0, 90.0, 160.0].enumerated() {
            for candidate in rings[ringIndex] {
                let distance = Geo.distance(from: secondPoint, to: candidate)
                XCTAssertEqual(distance, expectedMeters, accuracy: 4.0, "ring \(ringIndex) offset distance")
            }
        }
        // Antimeridian safety via Geo.move: all 4 probes stay valid across ±180°.
        let datelineRings = LookAroundNearbySearch.probeRings(around: LocationCoordinate(latitude: 0, longitude: 179.9999))
        XCTAssertTrue(datelineRings.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isValid) })

        // Ring 1 hit short-circuits outer rings AND immediately cancels slow siblings without blocking.
        actor ProbeRecorder {
            var calls: [LocationCoordinate] = []
            var cancelledSiblings = 0
            func record(_ coord: LocationCoordinate) { calls.append(coord) }
            func recordCancellation() { cancelledSiblings += 1 }
        }
        let recorder = ProbeRecorder()
        let ring1 = rings[0]
        let resolved: (LocationCoordinate, String)? = try await LookAroundNearbySearch.resolve(around: secondPoint) { coord in
            await recorder.record(coord)
            if coord == ring1[1] { return "east" }
            if coord == ring1[0] {
                do {
                    try await Task.sleep(for: .seconds(30))
                    return nil
                } catch is CancellationError {
                    await recorder.recordCancellation()
                    throw CancellationError()
                }
            }
            return nil
        }
        XCTAssertEqual(resolved?.0, ring1[1])
        XCTAssertEqual(resolved?.1, "east")
        let ring1Calls = await recorder.calls
        XCTAssertEqual(ring1Calls.count, 5, "exact (1) + ring 1 (4) only; outer rings must not fire after hit")
        let cancelledCount = await recorder.cancelledSiblings
        XCTAssertEqual(cancelledCount, 1, "slow sibling must be cancelled instead of delaying the available scene")

        // All-error ring stops immediately and throws (propagates honest failure instead of .unavailable).
        struct ThrottledError: LocalizedError { var errorDescription: String? { "Throttled" } }
        let errorFetcher = ScriptedLookAroundFetcher()
        let errorController = LookAroundController(fetcher: errorFetcher)
        await errorFetcher.enqueue { _ in nil } // exact miss
        for _ in 0..<4 { await errorFetcher.enqueue { _ in throw ThrottledError() } } // ring 1 all error
        errorController.requestLookAround(at: secondPoint)
        try await waitUntil("ring error propagates as failed") {
            if case .failed(let coord, let msg) = errorController.phase {
                return coord == self.secondPoint && msg.contains("Throttled")
            }
            return false
        }
        let errorCalls = await errorFetcher.requestedCoordinates.count
        XCTAssertEqual(errorCalls, 5, "must stop after ring 1 error burst instead of hammering outer rings")

        // Controller probes exact first, then every nearby ring in order, and stops cleanly when all return nil.
        let fetcher = ScriptedLookAroundFetcher()
        let controller = LookAroundController(fetcher: fetcher)
        controller.requestLookAround(at: secondPoint)
        try await waitUntil("all rings exhausted") { controller.phase == .unavailable(self.secondPoint) }
        let requested = await fetcher.requestedCoordinates
        XCTAssertEqual(requested.first, secondPoint, "exact coordinate must be tried first")
        XCTAssertEqual(requested.count, 1 + rings.flatMap { $0 }.count,
                       "when exact and all nearby offsets return nil, controller probes exact + all rings then reports unavailable")
        XCTAssertEqual(Set(requested[1...4]), Set(rings[0]), "ring 1 coordinates must all be probed before outer rings")
        XCTAssertEqual(Set(requested[5...8]), Set(rings[1]), "ring 2 coordinates must all be probed next")
        XCTAssertEqual(Set(requested[9...12]), Set(rings[2]), "ring 3 coordinates must all be probed last")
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
        try await waitUntil("released first task finishes controller cleanup") { controller.activeTaskCount == 0 }
        XCTAssertEqual(controller.phase, .unavailable(secondPoint), "stale first request must not overwrite second")

        // Dismiss while a request is in flight stays idle even after the slow request resolves.
        let dismissGate = ReconnectTestGate()
        let beforeDismiss = await fetcher.requestedCoordinates.count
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
        try await waitUntil("released dismissed task finishes controller cleanup") { controller.activeTaskCount == 0 }
        XCTAssertEqual(controller.phase, .idle, "late completion after dismiss must stay idle")
    }

    func testSimulationMapCanvasRendersSingleLookAroundPin() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/SimulationView.swift")
        XCTAssertEqual(source.components(separatedBy: "LookAroundMapPinView()").count - 1, 1,
                       "Look Around annotation pin must appear exactly once in SimulationMapCanvas")
    }

    func testMapKitLookAroundFetcherUsesCancellableBridgeInsteadOfHangingAsyncScene() throws {
        let source = try MapLayerConfigurationTests.viewSource("PathChanger/UI/MapLookAroundAndModes.swift")
        let start = try XCTUnwrap(source.range(of: "struct MapKitLookAroundSceneFetcher"))
        let end = try XCTUnwrap(source.range(of: "enum LookAroundPhase", range: start.upperBound..<source.endIndex))
        let body = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(body.contains("request.scene"),
                       "MKLookAroundSceneRequest.cancel() never resumes async `request.scene` on macOS, deadlocking TaskGroup cancellation")
        XCTAssertTrue(body.contains("getSceneWithCompletionHandler") && body.contains("LookAroundCancellableBridge"),
                      "MapKitLookAroundSceneFetcher must bridge getSceneWithCompletionHandler through LookAroundCancellableBridge")
    }

    func testCancellableBridgeResumesImmediatelyOnCancelAndTimeoutEvenWhenCallbackNeverFires() async throws {
        // 1. Cancellation resumes immediately even when the underlying callback never runs,
        //    invokes onCancel once, and safely ignores a late callback after cancel.
        actor CancelTracker {
            var cancelCount = 0
            var lateComplete: ((Result<String?, Error>) -> Void)?
            func recordCancel() { cancelCount += 1 }
            func store(_ finish: @escaping (Result<String?, Error>) -> Void) { lateComplete = finish }
            func fireLate() { lateComplete?(.success("late")) }
        }
        let tracker = CancelTracker()
        let started = ReconnectTestGate()
        let task = Task<String?, Error> {
            try await LookAroundCancellableBridge.run(timeoutSeconds: 10) { finish in
                Task {
                    await tracker.store(finish)
                    await started.open()
                }
            } onCancel: {
                Task { await tracker.recordCancel() }
            }
        }
        await started.wait()
        let cancelStart = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled bridge must throw CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 1.0,
                              "cancelled bridge must resume immediately without waiting for a non-cooperative callback")
        }
        await tracker.fireLate() // Must not crash or double-resume.
        try await waitUntil("onCancel invoked") { await tracker.cancelCount == 1 }

        // 2. LookAroundNearbySearch ring-1 hit completes immediately even when siblings use
        //    a non-cooperative callback bridged through LookAroundCancellableBridge (repro of live hang).
        let center = secondPoint
        let rings = LookAroundNearbySearch.probeRings(around: center)
        let ring1 = rings[0]
        let ringStart = Date()
        let match: (LocationCoordinate, String)? = try await LookAroundNearbySearch.resolve(around: center) { coord -> String? in
            if coord == ring1[2] { return "south" }
            if coord == center || coord == ring1[0] { return nil }
            // Simulate MapKit's MKLookAroundSceneRequest.cancel() never invoking completion handler:
            return try await LookAroundCancellableBridge.run(timeoutSeconds: 10) { _ in } onCancel: {}
        }
        XCTAssertEqual(match?.0, ring1[2])
        XCTAssertEqual(match?.1, "south")
        XCTAssertLessThan(Date().timeIntervalSince(ringStart), 1.0,
                          "ring-1 hit must return immediately when cancelled siblings never invoke their callbacks")

        // 3. Uncancelled callback that never completes fails cleanly on timeout instead of hanging forever.
        let timeoutTracker = CancelTracker()
        do {
            let _: String? = try await LookAroundCancellableBridge.run(timeoutSeconds: 0.05) { _ in
            } onCancel: {
                Task { await timeoutTracker.recordCancel() }
            }
            XCTFail("timed-out bridge must throw an error")
        } catch is LookAroundLookupTimeoutError {
            try await waitUntil("timeout cancels underlying request") { await timeoutTracker.cancelCount == 1 }
        }

        // 4. Normal completion (value, nil, error) cancels timeout task cleanly and never invokes onCancel;
        //    non-finite timeoutSeconds (.infinity) is guarded without trapping.
        struct BridgeError: Error {}
        let normalCancel = CancelTracker()
        let timersCancelled = OSAllocatedUnfairLock(initialState: 0)
        let resultValue: String? = try await LookAroundCancellableBridge.run(timeoutSeconds: .infinity) { finish in
            finish(.success("ok"))
        } onCancel: { Task { await normalCancel.recordCancel() } }
        XCTAssertEqual(resultValue, "ok")
        let emptyValue: String? = try await LookAroundCancellableBridge.run(timeoutSeconds: 10, onTimeoutCancelled: {
            timersCancelled.withLock { $0 += 1 }
        }) { finish in finish(.success(nil)) } onCancel: { Task { await normalCancel.recordCancel() } }
        XCTAssertNil(emptyValue)
        do {
            let _: String? = try await LookAroundCancellableBridge.run(timeoutSeconds: 10, onTimeoutCancelled: {
                timersCancelled.withLock { $0 += 1 }
            }) { finish in finish(.failure(BridgeError())) } onCancel: { Task { await normalCancel.recordCancel() } }
            XCTFail("error completion must propagate")
        } catch is BridgeError {}
        try await waitUntil("both timeout tasks cancelled") { timersCancelled.withLock { $0 == 2 } }
        let normalCancelCount = await normalCancel.cancelCount
        XCTAssertEqual(normalCancelCount, 0, "normal completion must cancel timeout and never call onCancel")

        // 4b. Overall deadline bounds exact + rings together instead of stacking timeouts across rings.
        let overallStart = Date()
        do {
            let _: (LocationCoordinate, String)? = try await LookAroundNearbySearch.resolve(
                around: center, overallTimeoutSeconds: 0.08
            ) { coord in
                if coord == center { return nil }
                return try await LookAroundCancellableBridge.run(timeoutSeconds: 10) { _ in } onCancel: {}
            }
            XCTFail("overall deadline must throw timeout")
        } catch is LookAroundLookupTimeoutError {
            XCTAssertLessThan(Date().timeIntervalSince(overallStart), 1.0)
        }

        // 5. Deterministically pre-cancelled task never calls start or onCancel.
        let preGate = ReconnectTestGate()
        let preCancel = CancelTracker()
        actor StartFlag { var ran = false; func mark() { ran = true } }
        let preStart = StartFlag()
        let preTask = Task<String?, Error> {
            await preGate.wait()
            return try await LookAroundCancellableBridge.run(timeoutSeconds: 10) { _ in
                Task { await preStart.mark() }
            } onCancel: {
                Task { await preCancel.recordCancel() }
            }
        }
        preTask.cancel()
        await preGate.open()
        do {
            _ = try await preTask.value
            XCTFail("pre-cancelled bridge must throw CancellationError")
        } catch is CancellationError {}
        let didRunPreStart = await preStart.ran
        let preCancelCount = await preCancel.cancelCount
        XCTAssertFalse(didRunPreStart, "pre-cancelled bridge must not invoke start")
        XCTAssertEqual(preCancelCount, 0, "pre-cancelled bridge must not spuriously invoke onCancel")

        // 6. Cancel arriving during `start` defers `onCancel` until strictly after `start` returns.
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let cancelDuringStart = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let midGate = ReconnectTestGate()
        let startEntered = ReconnectTestGate()
        let midTask = Task<String?, Error> {
            await midGate.wait()
            return try await LookAroundCancellableBridge.run(timeoutSeconds: 10) { _ in
                events.withLock { $0.append("start-begin") }
                cancelDuringStart.withLock { $0 }?()
                events.withLock { $0.append("start-end") }
                Task { await startEntered.open() }
            } onCancel: {
                events.withLock { $0.append("cancel") }
            }
        }
        cancelDuringStart.withLock { $0 = { midTask.cancel() } }
        await midGate.open()
        do {
            _ = try await midTask.value
        } catch is CancellationError {}
        await startEntered.wait()
        try await waitUntil("deferred cancel ran") { events.withLock { $0.count == 3 } }
        XCTAssertEqual(events.withLock { $0 }, ["start-begin", "start-end", "cancel"],
                       "onCancel must run strictly after start returns, never concurrently during start")
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            if Date() > deadline { XCTFail("Timed out waiting for: \(what)"); return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
