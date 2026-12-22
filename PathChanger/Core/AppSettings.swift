//
//  AppSettings.swift
//  PathChanger
//
//  Centralized configuration management with security-conscious defaults
//

import Foundation

@MainActor
class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let legacyLocationSemanticsKeys = [
        "safeModeTeleport",
        "safeModeJoystick",
        "addGPSDrift",
        "cooldownReminder",
        "cooldownSeconds",
        "autoCooldown",
        // Removed dead setting (F-15/F-26): the tunnel layer never consumed it.
        "tunnelTimeout",
    ]

    static func removeLegacyLocationSemantics(from defaults: UserDefaults) {
        for key in legacyLocationSemanticsKeys {
            defaults.removeObject(forKey: key)
        }
    }

    private let defaults: UserDefaults

    // MARK: - Timeout Settings (SEC-02 / BL-019 Fix)

    @Published private var _commandTimeout: Double
    var commandTimeout: Double {
        get { _commandTimeout }
        set {
            let clamped = Self.clampCommandTimeout(newValue)
            _commandTimeout = clamped
            defaults.set(clamped, forKey: "commandTimeout")
        }
    }

    // MARK: - Rate Limiting Settings

    @Published private var _rateLimitCapacity: Int
    var rateLimitCapacity: Int {
        get { _rateLimitCapacity }
        set {
            let clamped = Self.clampRateLimitCapacity(newValue)
            _rateLimitCapacity = clamped
            defaults.set(clamped, forKey: "rateLimitCapacity")
        }
    }

    @Published private var _rateLimitRefillRate: Double
    var rateLimitRefillRate: Double {
        get { _rateLimitRefillRate }
        set {
            let clamped = Self.clampRateLimitRefillRate(newValue)
            _rateLimitRefillRate = clamped
            defaults.set(clamped, forKey: "rateLimitRefillRate")
        }
    }

    // MARK: - Initialization

    init(defaults: UserDefaults = AppPreferences.store) {
        self.defaults = defaults
        Self.removeLegacyLocationSemantics(from: defaults)

        if defaults.object(forKey: "commandTimeout") != nil {
            let saved = defaults.double(forKey: "commandTimeout")
            let clamped = Self.clampCommandTimeout(saved)
            self._commandTimeout = clamped
            if saved != clamped {
                defaults.set(clamped, forKey: "commandTimeout")
            }
        } else {
            self._commandTimeout = AppConstants.Timeout.defaultCommandTimeout
        }

        if defaults.object(forKey: "rateLimitCapacity") != nil {
            let saved = defaults.integer(forKey: "rateLimitCapacity")
            let clamped = Self.clampRateLimitCapacity(saved)
            self._rateLimitCapacity = clamped
            if saved != clamped {
                defaults.set(clamped, forKey: "rateLimitCapacity")
            }
        } else {
            self._rateLimitCapacity = AppConstants.RateLimiting.tokenBucketCapacity
        }

        if defaults.object(forKey: "rateLimitRefillRate") != nil {
            let saved = defaults.double(forKey: "rateLimitRefillRate")
            let clamped = Self.clampRateLimitRefillRate(saved)
            self._rateLimitRefillRate = clamped
            if saved != clamped {
                defaults.set(clamped, forKey: "rateLimitRefillRate")
            }
        } else {
            self._rateLimitRefillRate = AppConstants.RateLimiting.tokenRefillRate
        }
    }

    private static func clampCommandTimeout(_ value: Double) -> Double {
        guard value.isFinite else { return AppConstants.Timeout.defaultCommandTimeout }
        return min(max(value, AppConstants.Timeout.commandTimeoutMin), AppConstants.Timeout.commandTimeoutMax)
    }

    private static func clampRateLimitCapacity(_ value: Int) -> Int {
        min(max(value, AppConstants.RateLimiting.minCapacity), AppConstants.RateLimiting.maxCapacity)
    }

    private static func clampRateLimitRefillRate(_ value: Double) -> Double {
        guard value.isFinite else { return AppConstants.RateLimiting.tokenRefillRate }
        return min(max(value, AppConstants.RateLimiting.minRefillRate), AppConstants.RateLimiting.maxRefillRate)
    }

    // MARK: - Reset to Defaults

    func resetToDefaults() {
        commandTimeout = AppConstants.Timeout.defaultCommandTimeout
        rateLimitCapacity = AppConstants.RateLimiting.tokenBucketCapacity
        rateLimitRefillRate = AppConstants.RateLimiting.tokenRefillRate
    }
}
