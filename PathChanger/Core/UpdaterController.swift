//
//  UpdaterController.swift
//  PathChanger
//
//  Sparkle auto-update integration for SwiftUI
//

import Foundation
import Sparkle

/// Controller for managing app updates via Sparkle
///
/// This class wraps SPUStandardUpdaterController for use in SwiftUI.
/// It handles automatic update checks and provides a manual check action.
@MainActor
final class UpdaterController: ObservableObject {

    // MARK: - Properties

    /// The underlying Sparkle updater controller
    private let updaterController: SPUStandardUpdaterController

    /// Exposes whether the updater can check for updates
    @Published private(set) var canCheckForUpdates: Bool = false

    // MARK: - Initialization

    init() {
        // Initialize the updater controller
        // startingUpdater: true means it will automatically check for updates
        // based on the user's preferences
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )

        // Observe when the updater can check for updates
        updaterController.updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }

    // MARK: - Public Methods

    /// Manually trigger an update check
    /// This opens the Sparkle update window if an update is available
    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    /// Get the underlying SPUUpdater for advanced configuration
    var updater: SPUUpdater {
        updaterController.updater
    }
}

/// What launch and the menu need from Sparkle: a seam so tests never create Sparkle.
@MainActor
protocol UpdateChecking: AnyObject {
    func checkForUpdates()
}

extension UpdaterController: UpdateChecking {}

/// Creates Sparkle's updater once, when the app finishes launching, so its scheduled update
/// checks run (AUDIT-14: a `lazy` updater was created only by the Check for Updates menu item,
/// so automatic checks never started). It is created only while background services are
/// allowed: never under a test host, never in a scripted release-testing run (PR 15 review).
@MainActor
final class UpdaterLaunch {
    private let backgroundServicesAllowed: @MainActor () -> Bool
    private let makeUpdater: @MainActor () -> any UpdateChecking
    private(set) var updater: (any UpdateChecking)?

    init(
        backgroundServicesAllowed: @escaping @MainActor () -> Bool = {
            UpdaterLaunch.allowsUpdater(automaticStartup: AppRuntimeEnvironment.allowsAutomaticStartup)
        },
        makeUpdater: @escaping @MainActor () -> any UpdateChecking = { UpdaterController() }
    ) {
        self.backgroundServicesAllowed = backgroundServicesAllowed
        self.makeUpdater = makeUpdater
    }

    /// Background services are allowed (not a test host) and this is not a scripted run.
    nonisolated static func allowsUpdater(
        automaticStartup: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        buildFlavor: LocationInjectorBuildFlavor = .current
    ) -> Bool {
        automaticStartup && !LocationInjectorFactory.usesScriptedInjector(environment: environment, buildFlavor: buildFlavor)
    }

    /// Called from `applicationDidFinishLaunching`; later calls keep the same updater.
    func startIfAllowed() {
        guard updater == nil, backgroundServicesAllowed() else { return }
        updater = makeUpdater()
    }

    /// The Check for Updates menu item. Under a test host nothing exists, so nothing happens.
    func checkForUpdates() {
        startIfAllowed()
        updater?.checkForUpdates()
    }
}
