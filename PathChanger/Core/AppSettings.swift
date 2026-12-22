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

    @Published var commandTimeout: Double {
        didSet {
            let clamped = Self.clampCommandTimeout(commandTimeout)
            if commandTimeout != clamped {
                commandTimeout = clamped
                return
            }
            defaults.set(clamped, forKey: "commandTimeout")
        }
    }

    // MARK: - Rate Limiting Settings

    @Published var rateLimitCapacity: Int {
        didSet {
            let clamped = Self.clampRateLimitCapacity(rateLimitCapacity)
            if rateLimitCapacity != clamped {
                rateLimitCapacity = clamped
                return
            }
            defaults.set(clamped, forKey: "rateLimitCapacity")
        }
    }

    @Published var rateLimitRefillRate: Double {
        didSet {
            let clamped = Self.clampRateLimitRefillRate(rateLimitRefillRate)
            if rateLimitRefillRate != clamped {
                rateLimitRefillRate = clamped
                return
            }
            defaults.set(clamped, forKey: "rateLimitRefillRate")
        }
    }

    // MARK: - Initialization

    init(defaults: UserDefaults = AppPreferences.store) {
        self.defaults = defaults
        Self.removeLegacyLocationSemantics(from: defaults)
        let savedCommandTimeout = defaults.double(forKey: "commandTimeout")
        self.commandTimeout = savedCommandTimeout > 0
            ? Self.clampCommandTimeout(savedCommandTimeout)
            : AppConstants.Timeout.defaultCommandTimeout

        let savedRateLimitCapacity = defaults.integer(forKey: "rateLimitCapacity")
        self.rateLimitCapacity = savedRateLimitCapacity > 0
            ? Self.clampRateLimitCapacity(savedRateLimitCapacity)
            : AppConstants.RateLimiting.tokenBucketCapacity

        let savedRateLimitRefillRate = defaults.double(forKey: "rateLimitRefillRate")
        self.rateLimitRefillRate = savedRateLimitRefillRate > 0
            ? Self.clampRateLimitRefillRate(savedRateLimitRefillRate)
            : AppConstants.RateLimiting.tokenRefillRate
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
