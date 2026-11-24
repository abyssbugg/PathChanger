//
//  LocationCoordinateTests.swift
//  PathChangerTests
//
//  Unit tests for LocationCoordinate model
//

import XCTest
@testable import PathChanger

final class LocationCoordinateTests: XCTestCase {

    // MARK: - Validity Tests

    func testValidCoordinate() {
        let coord = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        XCTAssertTrue(coord.isValid)
    }

    func testInvalidLatitudeTooHigh() {
        let coord = LocationCoordinate(latitude: 91.0, longitude: 0.0)
        XCTAssertFalse(coord.isValid)
    }

    func testInvalidLatitudeTooLow() {
        let coord = LocationCoordinate(latitude: -91.0, longitude: 0.0)
        XCTAssertFalse(coord.isValid)
    }

    func testInvalidLongitudeTooHigh() {
        let coord = LocationCoordinate(latitude: 0.0, longitude: 181.0)
        XCTAssertFalse(coord.isValid)
    }

    func testInvalidLongitudeTooLow() {
        let coord = LocationCoordinate(latitude: 0.0, longitude: -181.0)
        XCTAssertFalse(coord.isValid)
    }

    func testBoundaryLatitude() {
        let north = LocationCoordinate(latitude: 90.0, longitude: 0.0)
        let south = LocationCoordinate(latitude: -90.0, longitude: 0.0)
        XCTAssertTrue(north.isValid)
        XCTAssertTrue(south.isValid)
    }

    func testBoundaryLongitude() {
        let east = LocationCoordinate(latitude: 0.0, longitude: 180.0)
        let west = LocationCoordinate(latitude: 0.0, longitude: -180.0)
        XCTAssertTrue(east.isValid)
        XCTAssertTrue(west.isValid)
    }

    // MARK: - Equality Tests

    func testEquality() {
        let coord1 = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        let coord2 = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        XCTAssertEqual(coord1, coord2)
    }

    func testInequality() {
        let coord1 = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        let coord2 = LocationCoordinate(latitude: 40.7128, longitude: -74.0060)
        XCTAssertNotEqual(coord1, coord2)
    }

    // MARK: - Formatting Tests

    func testFormattedString() {
        let coord = LocationCoordinate(latitude: 35.676200, longitude: 139.650300)
        XCTAssertEqual(coord.formattedString, "35.676200, 139.650300")
    }

    func testFormattedShort() {
        let coord = LocationCoordinate(latitude: 35.676234, longitude: 139.650345)
        XCTAssertEqual(coord.formattedShort, "35.6762, 139.6503")
    }

    // MARK: - Codable Tests

    func testCodable() throws {
        let original = LocationCoordinate(latitude: 35.6762, longitude: 139.6503)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LocationCoordinate.self, from: encoded)
        XCTAssertEqual(original, decoded)
    }

    // MARK: - Preset Location Tests

    func testPresetLocationsAreValid() {
        for preset in PresetLocation.allCases {
            XCTAssertTrue(preset.coordinate.isValid, "Preset \(preset.rawValue) should have valid coordinates")
        }
    }

    // MARK: - Finite-value Tests

    func testDMSStringWithNonFiniteCoordinateDoesNotTrap() {
        // Int(Double) traps on NaN/Inf: a coordinate that never passed validation
        // must render as unavailable, not crash the view.
        XCTAssertEqual(
            LocationCoordinate(latitude: .nan, longitude: .infinity).dmsString,
            "—"
        )
        // A finite but absurd magnitude must not trap Int(...) either.
        XCTAssertTrue(
            LocationCoordinate(latitude: 1e300, longitude: 0).dmsString.contains("—")
        )
        // Valid coordinates still format normally.
        XCTAssertTrue(
            LocationCoordinate(latitude: 35.0, longitude: 139.0).dmsString.contains("35")
        )
    }

    func testGeoDistanceBetweenNearAntipodalPointsStaysFinite() {
        // Haversine rounding can push the term a hair past 1.0; an unclamped
        // sqrt(1 - term) made the distance NaN.
        let distance = Geo.distance(
            from: LocationCoordinate(latitude: 0, longitude: 0),
            to: LocationCoordinate(latitude: 0, longitude: 180)
        )
        XCTAssertTrue(distance.isFinite)
        XCTAssertEqual(distance, .pi * Geo.earthRadiusMeters, accuracy: 1_000)
    }

    func testGeoMoveNearThePoleStaysFinite() {
        // asin's domain is [-1, 1]; rounding near the pole could push the argument
        // outside it and produce a NaN latitude.
        let moved = Geo.move(
            from: LocationCoordinate(latitude: 89.9, longitude: 0),
            distanceMeters: 100_000,
            bearingDegrees: 0
        )
        XCTAssertTrue(moved.latitude.isFinite)
        XCTAssertTrue(moved.longitude.isFinite)
    }
}
