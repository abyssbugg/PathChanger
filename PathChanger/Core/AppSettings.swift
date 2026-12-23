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
        self._commandTimeout = Self.loadDouble(
            key: "commandTimeout",
            defaultValue: AppConstants.Timeout.defaultCommandTimeout,
            clamp: Self.clampCommandTimeout,
            in: defaults
        )
        self._rateLimitCapacity = Self.loadInt(
            key: "rateLimitCapacity",
            defaultValue: AppConstants.RateLimiting.tokenBucketCapacity,
            clamp: Self.clampRateLimitCapacity,
            in: defaults
        )
        self._rateLimitRefillRate = Self.loadDouble(
            key: "rateLimitRefillRate",
            defaultValue: AppConstants.RateLimiting.tokenRefillRate,
            clamp: Self.clampRateLimitRefillRate,
            in: defaults
        )
    }

    private static func persistedNumber(forKey key: String, in defaults: UserDefaults) -> NSNumber? {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number
    }

    private static func loadDouble(
        key: String,
        defaultValue: Double,
        clamp: (Double) -> Double,
        in defaults: UserDefaults
    ) -> Double {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        guard let number = persistedNumber(forKey: key, in: defaults) else {
            defaults.set(defaultValue, forKey: key)
            return defaultValue
        }
        let saved = number.doubleValue
        let clamped = clamp(saved)
        if saved != clamped {
            defaults.set(clamped, forKey: key)
        }
        return clamped
    }

    private static func loadInt(
        key: String,
        defaultValue: Int,
        clamp: (Int) -> Int,
        in defaults: UserDefaults
    ) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        guard let number = persistedNumber(forKey: key, in: defaults) else {
            defaults.set(defaultValue, forKey: key)
            return defaultValue
        }
        let saved = number.intValue
        let clamped = clamp(saved)
        if saved != clamped {
            defaults.set(clamped, forKey: key)
        }
        return clamped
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
