//
//  SimulationSpeed.swift
//  PathChanger
//
//  Speed presets for location simulation.
//  Extracted verbatim from SimulationEngine.swift (F-26 dead-code excision):
//  the legacy 3-mode engine classes were removed, but SimulationSpeed is live —
//  used by SimulationStateManager, SimulationPlanner, StopTravelPlan,
//  RouteInterpolator, RoadRouter, RoutePreview and the UI.
//

import Foundation

// MARK: - Speed Presets

/// Speed presets for location simulation.
///
/// `SimulationSpeed` defines realistic movement speeds for simulating location changes.
/// Each preset includes the appropriate update interval for smooth, natural-looking movement.
///
/// ## Overview
///
/// Choose a speed that matches your testing scenario:
///
/// | Speed | Movement | Realistic Use Case |
/// |-------|----------|-------------------|
/// | Walking | 5 km/h | Pedestrian navigation |
/// | Running | 11 km/h | Fitness tracking |
/// | Cycling | 20 km/h | Bike navigation |
/// | Driving | 50 km/h | City driving |
/// | Fast | 100 km/h | Highway driving |
/// | Teleport | Instant | Quick location changes |
///
/// ## Example
///
/// ```swift
/// let engine = SimulationEngine()
/// engine.speed = .cycling
///
/// // Get speed information
/// print("Speed: \(engine.speed.metersPerSecond) m/s")
/// print("Updates every: \(engine.speed.updateInterval) seconds")
/// ```
enum SimulationSpeed: String, CaseIterable, Identifiable {
    case walking = "Walking"
    case running = "Running"
    case cycling = "Cycling"
    case driving = "Driving"
    case fast = "Fast"
    case teleport = "Instant"

    var id: String { rawValue }

    var displayName: String { rawValue }

    /// Speed in meters per second
    var metersPerSecond: Double {
        switch self {
        case .walking: return 1.4      // ~5 km/h
        case .running: return 3.0      // ~11 km/h
        case .cycling: return 5.5      // ~20 km/h
        case .driving: return 13.9     // ~50 km/h
        case .fast: return 27.8        // ~100 km/h
        case .teleport: return 1000.0  // Instant
        }
    }

    /// Update interval in seconds
    var updateInterval: TimeInterval {
        switch self {
        case .walking, .running: return 1.0
        case .cycling: return 0.5
        case .driving: return 0.3
        case .fast: return 0.2
        case .teleport: return 0.1
        }
    }

    /// Product-tuned speed used by the spoofing presets and shown in the UI.
    ///
    /// Deliberately distinct from ``metersPerSecond``, which is the raw physical speed the
    /// route interpolator uses. The two genuinely differ and cannot be merged: this table is
    /// not monotonic (`fast` is a city preset at 11.2 m/s, slower than `driving` at 15.6),
    /// whereas ``metersPerSecond`` is ordered by design and asserted to be so in
    /// `SimulationEngineTests`. Whether the presets should be re-tuned to match is a product
    /// decision, not a refactor.
    var presetMetersPerSecond: Double {
        switch self {
        case .walking: return 1.6
        case .cycling: return 5.4
        case .driving: return 15.6
        case .fast: return 11.2
        default: return metersPerSecond
        }
    }

    /// Icon for UI
    var icon: String {
        switch self {
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        case .driving: return "car.fill"
        case .fast: return "car.2.fill"
        case .teleport: return "location.fill"
        }
    }
}
