//
//  UpdaterController.swift
//  PathChanger
//
//  Sparkle auto-update integration for SwiftUI
//

import Combine
import Foundation
import Sparkle
import SwiftUI

/// Controller for managing app updates via Sparkle
///
/// This class wraps SPUStandardUpdaterController for use in SwiftUI.
/// It handles automatic update checks and provides a manual check action.
@MainActor
final class UpdaterController: ObservableObject {

    // MARK: - Properties

    /// The underlying Sparkle updater controller
    private let updaterController: SPUStandardUpdaterController
    private var cancellables: Set<AnyCancellable> = []

    /// Notifies observers (such as `UpdaterLaunch`) whenever Sparkle's state changes.
    var onStateChange: (@MainActor () -> Void)?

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

        // Observe Sparkle's KVO properties on the main queue so menu and Settings stay in sync.
        updaterController.updater.publisher(for: \.canCheckForUpdates, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                    self?.onStateChange?()
                }
            }
            .store(in: &cancellables)
        updaterController.updater.publisher(for: \.automaticallyChecksForUpdates, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                    self?.onStateChange?()
                }
            }
            .store(in: &cancellables)
        updaterController.updater.publisher(for: \.lastUpdateCheckDate, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.objectWillChange.send()
                    self?.onStateChange?()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Public Methods

    /// Live availability read directly from Sparkle so checks never race ahead of KVO delivery.
    var canCheckForUpdates: Bool {
        updaterController.updater.canCheckForUpdates
    }

    /// Directly backed by Sparkle's persistent preference (single source of truth).
    var automaticallyChecksForUpdates: Bool {
        get { updaterController.updater.automaticallyChecksForUpdates }
        set { updaterController.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Date of the last Sparkle update check, or nil if no check has been performed yet.
    var lastUpdateCheckDate: Date? {
        updaterController.updater.lastUpdateCheckDate
    }

    /// Manually trigger an update check
    /// This opens the Sparkle update window if an update is available
    func checkForUpdates() {
        guard updaterController.updater.canCheckForUpdates else { return }
        updaterController.checkForUpdates(nil)
    }

    /// Get the underlying SPUUpdater for advanced configuration
    var updater: SPUUpdater {
        updaterController.updater
    }
}

/// What launch, the menu, and Settings need from Sparkle: a seam so tests never create Sparkle.
@MainActor
protocol UpdateChecking: AnyObject {
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }
    var onStateChange: (@MainActor () -> Void)? { get set }
    func checkForUpdates()
}

extension UpdaterController: UpdateChecking {}

/// Creates Sparkle's updater once, when the app finishes launching, so its scheduled update
/// checks run (AUDIT-14: a `lazy` updater was created only by the Check for Updates menu item,
/// so automatic checks never started). It is created only while background services are
/// allowed: never under a test host, never in a scripted release-testing run (PR 15 review).
@MainActor
final class UpdaterLaunch: ObservableObject {
    /// Shared test-safe no-op instance used when no live updater is injected into the environment.
    static let unavailable = UpdaterLaunch(backgroundServicesAllowed: { false })

    private let backgroundServicesAllowed: @MainActor () -> Bool
    private let makeUpdater: @MainActor () -> any UpdateChecking
    private(set) var updater: (any UpdateChecking)?

    @Published private(set) var isAvailable: Bool = false
    @Published private(set) var canCheckForUpdates: Bool = false
    @Published private(set) var automaticallyChecksForUpdates: Bool = false
    @Published private(set) var lastUpdateCheckDate: Date?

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
        let created = makeUpdater()
        created.onStateChange = { [weak self] in
            self?.syncFromUpdater()
        }
        updater = created
        syncFromUpdater()
    }

    /// The Check for Updates action (menu bar and Settings). No-op under a test host
    /// or while Sparkle reports `canCheckForUpdates == false`.
    func checkForUpdates() {
        startIfAllowed()
        guard let updater, updater.canCheckForUpdates else { return }
        updater.checkForUpdates()
        syncFromUpdater()
    }

    /// Updates Sparkle's automatic update-check preference (no-op when updater is unavailable).
    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        startIfAllowed()
        guard let updater else { return }
        updater.automaticallyChecksForUpdates = enabled
        syncFromUpdater()
    }

    private func syncFromUpdater() {
        let nextAvailable = updater != nil
        let nextCanCheck = updater?.canCheckForUpdates ?? false
        let nextAutomatic = updater?.automaticallyChecksForUpdates ?? false
        let nextLastChecked = updater?.lastUpdateCheckDate
        if isAvailable != nextAvailable { isAvailable = nextAvailable }
        if canCheckForUpdates != nextCanCheck { canCheckForUpdates = nextCanCheck }
        if automaticallyChecksForUpdates != nextAutomatic { automaticallyChecksForUpdates = nextAutomatic }
        if lastUpdateCheckDate != nextLastChecked { lastUpdateCheckDate = nextLastChecked }
    }
}

/// App-menu Check for Updates button observing `UpdaterLaunch` so it stays disabled
/// whenever Sparkle cannot check (test host, scripted run, or active update session).
struct CheckForUpdatesMenuButton: View {
    @ObservedObject var updaterLaunch: UpdaterLaunch

    var body: some View {
        Button(L10n.SettingsPanel.checkForUpdates) {
            updaterLaunch.checkForUpdates()
        }
        .disabled(!updaterLaunch.canCheckForUpdates)
    }
}

/// Formats the update check status line shown in Settings → About.
enum UpdateStatusText {
    static func lastChecked(
        date: Date?,
        isAvailable: Bool,
        locale: Locale = .current,
        formatter: ((Date) -> String)? = nil
    ) -> String {
        guard isAvailable else { return L10n.SettingsPanel.updatesUnavailable }
        guard let date else { return L10n.SettingsPanel.updatesNeverChecked }
        let formatted = formatter?(date) ?? date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        )
        return String(format: L10n.SettingsPanel.updatesLastChecked, formatted)
    }
}

private struct UpdaterLaunchEnvironmentKey: EnvironmentKey {
    static var defaultValue: UpdaterLaunch? { nil }
}

extension EnvironmentValues {
    var updaterLaunch: UpdaterLaunch? {
        get { self[UpdaterLaunchEnvironmentKey.self] }
        set { self[UpdaterLaunchEnvironmentKey.self] = newValue }
    }
}
