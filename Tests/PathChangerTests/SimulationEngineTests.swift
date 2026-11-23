//
//  SimulationEngineTests.swift
//  PathChangerTests
//
//  Tests for the live types that lived in SimulationEngine.swift.
//  F-26 dead-code excision: the legacy 3-mode engine classes
//  (SimulationState, TeleportMode, RouteMode, JoystickMode, SimulationEngine)
//  were removed as unwired dead code; their tests went with them.
//  SimulationSpeed moved to PathChanger/Simulation/SimulationSpeed.swift and
//  remains covered here; SimulationModeType remains in Models/SimulationTypes.swift.
//

import XCTest
@testable import PathChanger

// MARK: - Simulation Speed Tests

final class SimulationSpeedTests: XCTestCase {

    func testAllSpeedCasesExist() {
        let allCases = SimulationSpeed.allCases

        XCTAssertEqual(allCases.count, 6)
        XCTAssertTrue(allCases.contains(.walking))
        XCTAssertTrue(allCases.contains(.running))
        XCTAssertTrue(allCases.contains(.cycling))
        XCTAssertTrue(allCases.contains(.driving))
        XCTAssertTrue(allCases.contains(.fast))
        XCTAssertTrue(allCases.contains(.teleport))
    }

    func testSpeedMetersPerSecond() {
        XCTAssertEqual(SimulationSpeed.walking.metersPerSecond, 1.4, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.running.metersPerSecond, 3.0, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.cycling.metersPerSecond, 5.5, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.driving.metersPerSecond, 13.9, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.fast.metersPerSecond, 27.8, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.teleport.metersPerSecond, 1000.0, accuracy: 0.1)
    }

    func testSpeedIncreases() {
        // Verify speeds are ordered from slowest to fastest
        XCTAssertLessThan(SimulationSpeed.walking.metersPerSecond, SimulationSpeed.running.metersPerSecond)
        XCTAssertLessThan(SimulationSpeed.running.metersPerSecond, SimulationSpeed.cycling.metersPerSecond)
        XCTAssertLessThan(SimulationSpeed.cycling.metersPerSecond, SimulationSpeed.driving.metersPerSecond)
        XCTAssertLessThan(SimulationSpeed.driving.metersPerSecond, SimulationSpeed.fast.metersPerSecond)
        XCTAssertLessThan(SimulationSpeed.fast.metersPerSecond, SimulationSpeed.teleport.metersPerSecond)
    }

    func testUpdateIntervals() {
        XCTAssertEqual(SimulationSpeed.walking.updateInterval, 1.0, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.running.updateInterval, 1.0, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.cycling.updateInterval, 0.5, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.driving.updateInterval, 0.3, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.fast.updateInterval, 0.2, accuracy: 0.1)
        XCTAssertEqual(SimulationSpeed.teleport.updateInterval, 0.1, accuracy: 0.1)
    }

    func testFasterSpeedsHaveShorterIntervals() {
        // Faster speeds should have shorter update intervals for smoother movement
        XCTAssertGreaterThanOrEqual(SimulationSpeed.walking.updateInterval, SimulationSpeed.cycling.updateInterval)
        XCTAssertGreaterThanOrEqual(SimulationSpeed.cycling.updateInterval, SimulationSpeed.driving.updateInterval)
        XCTAssertGreaterThanOrEqual(SimulationSpeed.driving.updateInterval, SimulationSpeed.fast.updateInterval)
        XCTAssertGreaterThanOrEqual(SimulationSpeed.fast.updateInterval, SimulationSpeed.teleport.updateInterval)
    }

    func testDisplayNames() {
        XCTAssertEqual(SimulationSpeed.walking.displayName, "Walking")
        XCTAssertEqual(SimulationSpeed.running.displayName, "Running")
        XCTAssertEqual(SimulationSpeed.cycling.displayName, "Cycling")
        XCTAssertEqual(SimulationSpeed.driving.displayName, "Driving")
        XCTAssertEqual(SimulationSpeed.fast.displayName, "Fast")
        XCTAssertEqual(SimulationSpeed.teleport.displayName, "Instant")
    }

    func testIcons() {
        XCTAssertEqual(SimulationSpeed.walking.icon, "figure.walk")
        XCTAssertEqual(SimulationSpeed.running.icon, "figure.run")
        XCTAssertEqual(SimulationSpeed.cycling.icon, "bicycle")
        XCTAssertEqual(SimulationSpeed.driving.icon, "car.fill")
        XCTAssertEqual(SimulationSpeed.fast.icon, "car.2.fill")
        XCTAssertEqual(SimulationSpeed.teleport.icon, "location.fill")
    }

    func testIdentifiableConformance() {
        for speed in SimulationSpeed.allCases {
            XCTAssertEqual(speed.id, speed.rawValue)
        }
    }
}

// MARK: - Simulation Mode Type Tests

final class SimulationModeTypeTests: XCTestCase {

    func testModeTypeValues() {
        XCTAssertEqual(SimulationModeType.teleport.rawValue, "teleport")
        XCTAssertEqual(SimulationModeType.route.rawValue, "route")
        XCTAssertEqual(SimulationModeType.joystick.rawValue, "joystick")
    }
}
