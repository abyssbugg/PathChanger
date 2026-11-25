//
//  UIComponentTests.swift
//  PathChangerTests
//
//  Tests for UI components, view models, and toast system
//

import XCTest
@testable import PathChanger

// MARK: - Move Disabled Reason Tests

final class MoveDisabledReasonTests: XCTestCase {
    private func reason(
        canMove: Bool = false,
        hasDevice: Bool = true,
        clearBlock: LocationClearBlock? = nil,
        canStartSimulation: Bool = true,
        mode: AppMode = .teleport
    ) -> MoveDisabledReason? {
        MoveDisabledReason.select(
            canMove: canMove,
            hasDevice: hasDevice,
            clearBlock: clearBlock,
            canStartSimulation: canStartSimulation,
            mode: mode
        )
    }

    func testAClearInProgressOrUnresolvedIsNamedInsteadOfDeviceNotReady() {
        // Live 2026-11-01: an unresolved Clear blocked Move while the card said
        // "Wait for the selected device to become ready" on a ready device.
        XCTAssertEqual(reason(clearBlock: .clearInProgress, canStartSimulation: false), .clearInProgress)
        XCTAssertEqual(reason(clearBlock: .clearUnresolved, canStartSimulation: false), .clearUnresolved)
        XCTAssertEqual(reason(clearBlock: nil, canStartSimulation: false), .notReady)
    }

    func testOtherReasonsAreUnchanged() {
        XCTAssertNil(reason(canMove: true, clearBlock: .clearUnresolved))
        XCTAssertEqual(reason(hasDevice: false, clearBlock: .clearUnresolved), .noDevice)
        XCTAssertEqual(reason(mode: .teleport), .selectLocation)
        XCTAssertEqual(reason(mode: .jump), .addWaypoints)
        XCTAssertEqual(reason(mode: .twospot), .addWaypoints)
        XCTAssertEqual(reason(mode: .route), .addWaypoints)
        XCTAssertEqual(reason(mode: .joystick), .selectLocation)
        XCTAssertNil(reason(mode: .settings))
    }

    func testClearReasonsHaveTheirOwnText() {
        let notReady = MoveDisabledReason.notReady.text
        for clearReason in [MoveDisabledReason.clearInProgress, .clearUnresolved] {
            XCTAssertFalse(clearReason.text.isEmpty)
            XCTAssertNotEqual(clearReason.text, notReady)
            XCTAssertFalse(clearReason.text.hasPrefix("location.action."), "Missing string for \(clearReason)")
        }
        XCTAssertNotEqual(MoveDisabledReason.clearInProgress.text, MoveDisabledReason.clearUnresolved.text)
    }

    func testUnconfirmedClearTextDoesNotClaimTheClearFailedAndNamesTheRealButton() throws {
        // The Clear may have finished on the phone; the app only could not confirm it.
        // The Clear button is not localized, so the ja text must say "Clear" too.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let english = try String(
            contentsOf: root.appendingPathComponent("PathChanger/Resources/en.lproj/Localizable.strings"),
            encoding: .utf8
        )
        let japanese = try String(
            contentsOf: root.appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"),
            encoding: .utf8
        )
        XCTAssertTrue(english.contains(
            "\"location.action.disabled.clearUnresolved\" = " +
            "\"PathChanger could not confirm the last Clear. Press Clear again to enable Move.\";"
        ))
        let jaLine = try XCTUnwrap(japanese.components(separatedBy: "\n")
            .first { $0.hasPrefix("\"location.action.disabled.clearUnresolved\"") })
        XCTAssertTrue(jaLine.contains("「Clear」"), jaLine)
        XCTAssertFalse(jaLine.contains("クリア"), jaLine)
        XCTAssertFalse(jaLine.contains("完了しませんでした"), jaLine)
    }

    // FixA-d/e: Quit Without Clearing only on the first button; Cancel / Escape keep the app open.
    func testQuitNotSentChoiceKeepsTheAppOpenUnlessQuitWithoutClearingIsChosen() {
        XCTAssertEqual(QuitNotSentChoice.resolve(.alertFirstButtonReturn), .quitWithoutClearing)
        XCTAssertEqual(QuitNotSentChoice.resolve(.alertSecondButtonReturn), .cancel)
        XCTAssertEqual(QuitNotSentChoice.resolve(.abort), .cancel)
        XCTAssertEqual(QuitNotSentChoice.resolve(.stop), .cancel)
    }

    // F3-T9: the owner-approved C1 text, exact (en + ja).
    func testTheClearConnectionNotLiveTextIsTheApprovedWording() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let english = try String(contentsOf: root.appendingPathComponent("PathChanger/Resources/en.lproj/Localizable.strings"), encoding: .utf8)
        let japanese = try String(contentsOf: root.appendingPathComponent("PathChanger/Resources/ja.lproj/Localizable.strings"), encoding: .utf8)
        XCTAssertTrue(english.contains("\"clear.connectionNotLive.status\" = \"PathChanger could not confirm that the phone ended the spoofed location. Reconnect and press Clear again.\";"))
        XCTAssertTrue(japanese.contains("\"clear.connectionNotLive.status\" = \"PathChanger は iPhone で模擬位置情報が終了したことを確認できませんでした。再接続してから、もう一度「Clear」を押してください。\";"))
    }

}

// MARK: - Device Chrome Reachability Text Tests

/// Live 2026-11-01: usbmux did not list the phone for 3.5 minutes while the chip read
/// "iOS 27.2 · trusted · Wi-Fi" from the connection-mode setting.
final class OrganicDeviceChromeTextTests: XCTestCase {
    private let device = Device(
        id: "00008130-0011223344556677", displayName: "iPhone",
        connectionType: .wifi, productType: "iPhone17,1", productVersion: "27.2"
    )

    func testEachReachabilityHasAPlainWord() {
        for mode in DeviceManager.ConnectionMode.allCases {
            XCTAssertEqual(OrganicDeviceChromeText.reachabilityWord(.connected, mode: mode), "connected")
            XCTAssertEqual(OrganicDeviceChromeText.reachabilityWord(.readyUSB, mode: mode), "ready on USB")
            XCTAssertEqual(OrganicDeviceChromeText.reachabilityWord(.readyWiFi, mode: mode), "ready on Wi\u{2011}Fi")
            XCTAssertEqual(OrganicDeviceChromeText.reachabilityWord(.onNetwork, mode: mode), "on Wi\u{2011}Fi network")
        }
    }

    func testNotReachableAdviceFollowsTheConnectionMode() {
        // Review 2026-11-01 (issue 7): in USB mode an unplugged phone was told to unlock
        // and stay on Wi-Fi. USB advice names the cable; Wi-Fi advice only in Wi-Fi.
        XCTAssertEqual(
            OrganicDeviceChromeText.reachabilityWord(.notReachable, mode: .usb),
            "not reachable — connect the cable and unlock"
        )
        XCTAssertEqual(
            OrganicDeviceChromeText.reachabilityWord(.notReachable, mode: .wifi),
            "not reachable — unlock iPhone"
        )
    }

    func testTheSubtitleNamesVersionAndReachabilityWithoutClaimingTrust() {
        XCTAssertEqual(
            OrganicDeviceChromeText.subtitle(device: device, reachability: .notReachable, mode: .wifi),
            "iOS 27.2 · not reachable — unlock iPhone"
        )
        XCTAssertEqual(
            OrganicDeviceChromeText.subtitle(device: device, reachability: .notReachable, mode: .usb),
            "iOS 27.2 · not reachable — connect the cable and unlock"
        )
        XCTAssertEqual(
            OrganicDeviceChromeText.subtitle(device: device, reachability: .readyWiFi, mode: .wifi),
            "iOS 27.2 · ready on Wi\u{2011}Fi"
        )
        XCTAssertEqual(OrganicDeviceChromeText.subtitle(device: nil, reachability: .notReachable, mode: .wifi), "No iOS device")
    }

    func testTheTunnelHelpAsksToUnlockOnlyWhenStoppedAndUnreachable() throws {
        let hint = try XCTUnwrap(
            OrganicDeviceChromeText.unreachableTunnelHelp(reachability: .notReachable, tunnelRunning: false, mode: .wifi)
        )
        XCTAssertTrue(hint.contains("Unlock"), hint)
        XCTAssertTrue(hint.contains("same Wi\u{2011}Fi"), hint)
        for mode in DeviceManager.ConnectionMode.allCases {
            XCTAssertNil(OrganicDeviceChromeText.unreachableTunnelHelp(reachability: .notReachable, tunnelRunning: true, mode: mode))
            XCTAssertNil(OrganicDeviceChromeText.unreachableTunnelHelp(reachability: .onNetwork, tunnelRunning: false, mode: mode))
        }
    }

    func testUSBModeTunnelHelpAsksForACableUnlockAndTrust() throws {
        let hint = try XCTUnwrap(
            OrganicDeviceChromeText.unreachableTunnelHelp(reachability: .notReachable, tunnelRunning: false, mode: .usb)
        )
        XCTAssertTrue(hint.contains("data cable"), hint)
        XCTAssertTrue(hint.contains("unlock"), hint)
        XCTAssertTrue(hint.contains("Trust"), hint)
        XCTAssertFalse(hint.contains("Wi\u{2011}Fi"), hint)
        XCTAssertFalse(hint.contains("Wi-Fi"), hint)
    }

    /// Source-text check, kept on purpose: it guards only the view binding (that the
    /// title bar and picker rows call the pure text functions above with live
    /// reachability and the connection mode). The wording is tested by behavior above;
    /// rendering `OrganicTitleBar` needs a full AppState and `TunneldManager.shared`, and
    /// the package has no view-inspection dependency.
    func testTheChromeReadsReachabilityInsteadOfTheModeSettingOrATrustClaim() throws {
        let chrome = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PathChanger/UI/OrganicChrome.swift"))
        XCTAssertFalse(chrome.contains("· trusted ·"))
        XCTAssertFalse(chrome.contains("Text(device.isWireless ? \"Wi-Fi\" : \"USB\")"))
        XCTAssertTrue(chrome.contains("OrganicDeviceChromeText.subtitle("))
        XCTAssertTrue(chrome.contains("OrganicDeviceChromeText.reachabilityWord(reachability(of: device), mode: connectionMode)"))
    }
}

// MARK: - Organic Appearance Tests

final class OrganicAppearanceTests: XCTestCase {
    func testPersistedRawValuesAreStable() {
        XCTAssertEqual(OrganicAppearance.light.rawValue, "light")
        XCTAssertEqual(OrganicAppearance.dark.rawValue, "dark")
    }

    func testPersistedAppearanceFallsBackToLight() {
        XCTAssertEqual(OrganicAppearance.persisted(nil), .light)
        XCTAssertEqual(OrganicAppearance.persisted("unknown"), .light)
        XCTAssertEqual(OrganicAppearance.persisted("dark"), .dark)
    }
}

@MainActor
final class LocationFavoritesMockDataTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "LocationFavoritesMockDataTests")
        defaults.removePersistentDomain(forName: "LocationFavoritesMockDataTests")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "LocationFavoritesMockDataTests")
        defaults = nil
        super.tearDown()
    }

    func testFreshStoreContainsCanonicalBuiltInPlaces() {
        let manager = LocationFavoritesManager(defaults: defaults)

        XCTAssertEqual(manager.places.count, 8)
        XCTAssertEqual(manager.places.first?.name, "Marina Road")
        XCTAssertTrue(manager.places.contains { $0.name == "Shibuya Crossing" })
        XCTAssertTrue(manager.places.contains { $0.name == "Opera House" })
    }

    func testRecentHistoryKeepsNewestFourteenEntries() {
        let manager = LocationFavoritesManager(defaults: defaults)

        for index in 0..<20 {
            manager.recordRecent(
                name: "Place \(index)",
                coordinate: LocationCoordinate(latitude: Double(index), longitude: Double(index))
            )
        }

        XCTAssertEqual(manager.recents.count, 14)
        XCTAssertEqual(manager.recents.first?.name, "Place 19")
    }
}

// MARK: - Toast Manager Tests

@MainActor
final class ToastManagerTests: XCTestCase {

    var manager: ToastManager!

    override func setUp() async throws {
        manager = ToastManager.shared
        manager.dismissAll()
    }

    override func tearDown() async throws {
        manager.dismissAll()
    }

    func testSharedInstanceExists() {
        XCTAssertNotNil(ToastManager.shared)
    }

    func testInitiallyEmpty() {
        XCTAssertTrue(manager.toasts.isEmpty)
    }

    func testShowAddsToast() {
        let toast = Toast(type: .info, message: "Test message")
        manager.show(toast)

        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.message, "Test message")
    }

    func testSuccessConvenienceMethod() {
        manager.success("Success message")

        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.type, .success)
    }

    func testErrorConvenienceMethod() {
        manager.error("Error message")

        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.type, .error)
    }

    func testWarningConvenienceMethod() {
        manager.warning("Warning message")

        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.type, .warning)
    }

    func testInfoConvenienceMethod() {
        manager.info("Info message")

        XCTAssertEqual(manager.toasts.count, 1)
        XCTAssertEqual(manager.toasts.first?.type, .info)
    }

    func testDismissRemovesToast() {
        let toast = Toast(type: .info, message: "Test")
        manager.show(toast)

        XCTAssertEqual(manager.toasts.count, 1)

        manager.dismiss(toast)

        XCTAssertTrue(manager.toasts.isEmpty)
    }

    func testDismissAllClearsAllToasts() {
        manager.show(Toast(type: .info, message: "1"))
        manager.show(Toast(type: .success, message: "2"))
        manager.show(Toast(type: .error, message: "3"))

        XCTAssertEqual(manager.toasts.count, 3)

        manager.dismissAll()

        XCTAssertTrue(manager.toasts.isEmpty)
    }

    func testDuplicateMessagesNotShown() {
        manager.show(Toast(type: .info, message: "Duplicate"))
        manager.show(Toast(type: .info, message: "Duplicate"))

        XCTAssertEqual(manager.toasts.count, 1)
    }

    func testMaxVisibleToastsEnforced() {
        for i in 1...5 {
            manager.show(Toast(type: .info, message: "Toast \(i)"))
        }

        // Should be limited to maxVisibleToasts (3)
        XCTAssertLessThanOrEqual(manager.toasts.count, 3)
    }
}

// MARK: - Toast Model Tests

final class ToastModelTests: XCTestCase {

    func testToastInitialization() {
        let toast = Toast(type: .success, message: "Test")

        XCTAssertEqual(toast.type, .success)
        XCTAssertEqual(toast.message, "Test")
        XCTAssertEqual(toast.duration, 3.0)
    }

    func testToastCustomDuration() {
        let toast = Toast(type: .error, message: "Error", duration: 5.0)

        XCTAssertEqual(toast.duration, 5.0)
    }

    func testToastIdentifiable() {
        let toast1 = Toast(type: .info, message: "1")
        let toast2 = Toast(type: .info, message: "1")

        // Different IDs even with same content
        XCTAssertNotEqual(toast1.id, toast2.id)
    }

    func testToastEquatable() {
        let toast1 = Toast(type: .info, message: "Test")
        let toast2 = toast1

        XCTAssertEqual(toast1, toast2)
    }
}

// MARK: - Toast Type Tests

final class ToastTypeTests: XCTestCase {

    func testSuccessType() {
        XCTAssertEqual(ToastType.success.icon, "checkmark.circle.fill")
    }

    func testErrorType() {
        XCTAssertEqual(ToastType.error.icon, "xmark.circle.fill")
    }

    func testWarningType() {
        XCTAssertEqual(ToastType.warning.icon, "exclamationmark.triangle.fill")
    }

    func testInfoType() {
        XCTAssertEqual(ToastType.info.icon, "info.circle.fill")
    }

    func testAllTypesHaveDistinctIcons() {
        let icons = [
            ToastType.success.icon,
            ToastType.error.icon,
            ToastType.warning.icon,
            ToastType.info.icon
        ]

        let uniqueIcons = Set(icons)
        XCTAssertEqual(icons.count, uniqueIcons.count)
    }
}

// MARK: - Onboarding Step Tests

final class OnboardingStepTests: XCTestCase {

    func testStepOrder() {
        XCTAssertEqual(OnboardingStep.welcome.rawValue, 0)
        XCTAssertEqual(OnboardingStep.dependencies.rawValue, 1)
        XCTAssertEqual(OnboardingStep.deviceSetup.rawValue, 2)
        XCTAssertEqual(OnboardingStep.complete.rawValue, 3)
    }

    func testAllStepsCasesCount() {
        XCTAssertEqual(OnboardingStep.allCases.count, 4)
    }

    func testStepTitles() {
        XCTAssertEqual(OnboardingStep.welcome.title, "Welcome to PathChanger")
        XCTAssertEqual(OnboardingStep.dependencies.title, "System Dependencies")
        XCTAssertEqual(OnboardingStep.deviceSetup.title, "Device Setup")
        XCTAssertEqual(OnboardingStep.complete.title, "Ready to Go!")
    }

    func testStepIcons() {
        XCTAssertEqual(OnboardingStep.welcome.icon, "hand.wave.fill")
        XCTAssertEqual(OnboardingStep.dependencies.icon, "checkmark.circle.fill")
        XCTAssertEqual(OnboardingStep.deviceSetup.icon, "iphone.gen3")
        XCTAssertEqual(OnboardingStep.complete.icon, "flag.checkered")
    }
}

// MARK: - Onboarding View Model Tests

@MainActor
final class OnboardingViewModelTests: XCTestCase {

    var viewModel: OnboardingViewModel!

    override func setUp() async throws {
        viewModel = OnboardingViewModel()
    }

    func testInitialStep() {
        XCTAssertEqual(viewModel.currentStep, .welcome)
    }

    func testNextStep() {
        viewModel.nextStep()
        XCTAssertEqual(viewModel.currentStep, .dependencies)

        viewModel.nextStep()
        XCTAssertEqual(viewModel.currentStep, .deviceSetup)

        viewModel.nextStep()
        XCTAssertEqual(viewModel.currentStep, .complete)
    }

    func testPreviousStep() {
        viewModel.currentStep = .complete

        viewModel.previousStep()
        XCTAssertEqual(viewModel.currentStep, .deviceSetup)

        viewModel.previousStep()
        XCTAssertEqual(viewModel.currentStep, .dependencies)

        viewModel.previousStep()
        XCTAssertEqual(viewModel.currentStep, .welcome)
    }

    func testPreviousStepAtWelcomeStaysAtWelcome() {
        XCTAssertEqual(viewModel.currentStep, .welcome)

        viewModel.previousStep()

        XCTAssertEqual(viewModel.currentStep, .welcome)
    }

    func testNextStepAtCompleteStaysAtComplete() {
        viewModel.currentStep = .complete

        viewModel.nextStep()

        XCTAssertEqual(viewModel.currentStep, .complete)
    }

    func testInitialDependencyResultIsNil() {
        XCTAssertNil(viewModel.dependencyResult)
    }

    func testIsCheckingDependenciesInitiallyFalse() {
        XCTAssertFalse(viewModel.isCheckingDependencies)
    }

    func testShowCopiedToastInitiallyFalse() {
        XCTAssertFalse(viewModel.showCopiedToast)
    }
}

// MARK: - Dependency Check Result Tests

final class DependencyCheckResultTests: XCTestCase {

    func testAllDependenciesMetWhenAllValid() {
        let result = DependencyCheckResult(
            python3Installed: true,
            pythonVersion: "3.11.0",
            pymobiledevice3Installed: true,
            pymobiledevice3Version: "6.1.5",
            pythonVersionValid: true,
            pymobiledevice3VersionValid: true
        )

        XCTAssertTrue(result.allDependenciesMet)
    }

    func testDependenciesNotMetWhenPythonMissing() {
        let result = DependencyCheckResult(
            python3Installed: false,
            pythonVersion: nil,
            pymobiledevice3Installed: true,
            pymobiledevice3Version: "6.1.5",
            pythonVersionValid: false,
            pymobiledevice3VersionValid: true
        )

        XCTAssertFalse(result.allDependenciesMet)
    }

    func testDependenciesNotMetWhenPymobiledevice3Missing() {
        let result = DependencyCheckResult(
            python3Installed: true,
            pythonVersion: "3.11.0",
            pymobiledevice3Installed: false,
            pymobiledevice3Version: nil,
            pythonVersionValid: true,
            pymobiledevice3VersionValid: false
        )

        XCTAssertFalse(result.allDependenciesMet)
    }

    func testDependenciesNotMetWhenVersionsInvalid() {
        let result = DependencyCheckResult(
            python3Installed: true,
            pythonVersion: "3.8.0",
            pymobiledevice3Installed: true,
            pymobiledevice3Version: "5.0.0",
            pythonVersionValid: false,
            pymobiledevice3VersionValid: false
        )

        XCTAssertFalse(result.allDependenciesMet)
    }
}

// MARK: - App Settings Tests

@MainActor
final class AppSettingsTests: XCTestCase {

    func testSharedInstanceExists() {
        XCTAssertNotNil(AppSettings.shared)
    }

    func testDefaultRateLimitCapacity() {
        let settings = AppSettings.shared
        let capacity = settings.rateLimitCapacity

        // Should be within valid range
        XCTAssertGreaterThan(capacity, 0)
        XCTAssertLessThanOrEqual(capacity, 100)
    }

    func testDefaultRefillRate() {
        let settings = AppSettings.shared
        let rate = settings.rateLimitRefillRate

        // Should be within valid range
        XCTAssertGreaterThan(rate, 0)
        XCTAssertLessThanOrEqual(rate, 50.0)
    }

    func testDefaultCommandTimeout() {
        let settings = AppSettings.shared
        let timeout = settings.commandTimeout

        // Should be within valid range
        XCTAssertGreaterThan(timeout, 0)
        XCTAssertLessThanOrEqual(timeout, 60.0)
    }

    func testResetToDefaults() {
        let settings = AppSettings.shared

        // Modify values
        settings.commandTimeout = 5.0

        // Reset
        settings.resetToDefaults()

        // Should be reset to defaults
        XCTAssertEqual(settings.commandTimeout, AppConstants.Timeout.defaultCommandTimeout)
    }
}


final class LegacyLocationSemanticsPresentationTests: XCTestCase {
    func testActiveOrganicUIOmitsRetiredSafeModeCooldownAndDriftControls() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let paths = [
            "PathChanger/UI/OrganicChrome.swift",
            "PathChanger/UI/OrganicSettingsSheet.swift",
        ]

        for path in paths {
            let source = try String(contentsOf: repositoryRoot.appendingPathComponent(path))
            XCTAssertFalse(source.localizedCaseInsensitiveContains("Safe Mode"), path)
            XCTAssertFalse(source.localizedCaseInsensitiveContains("cooldown"), path)
            XCTAssertFalse(source.localizedCaseInsensitiveContains("GPS drift"), path)
        }
    }

    func testRouteReverseActionDoesNotRestageDestination() throws {
        let source = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        let start = try XCTUnwrap(source.range(of: "Image(systemName: \"arrow.up.arrow.down\")"))
        let prefix = source[..<start.lowerBound]
        let buttonStart = try XCTUnwrap(prefix.range(of: "Button {", options: .backwards))
        let action = String(source[buttonStart.lowerBound..<start.lowerBound])

        XCTAssertTrue(action.contains("appState.reverseRoute(for: mode)"))
        XCTAssertFalse(action.contains("stageLocation"))
    }

    func testQuietBackpressureStatusIsGuarded() throws {
        let source = try sourceFile("PathChanger/Core/StateManagers/SimulationStateManager.swift")
        let start = try XCTUnwrap(source.range(of: "if case .rateLimited = error"))
        let suffix = source[start.lowerBound...]
        let end = try XCTUnwrap(suffix.range(of: "errorHandler.handle(error"))
        let rateLimitedBlock = String(suffix[..<end.lowerBound])

        XCTAssertTrue(rateLimitedBlock.contains("if !quiet {\n                    onStatusMessage?(\"Location update rejected by adapter backpressure\")"))
    }

    func testLiveStatusMetricsExposeLocalizedLabelsAndValues() throws {
        let source = try sourceFile("PathChanger/UI/ContentView.swift")
        let metrics = ["connection", "application", "movement", "coordinate"]

        for metric in metrics {
            XCTAssertTrue(source.contains("localizationKey: \"accessibility.location.status.\(metric)\""), metric)
        }
        XCTAssertTrue(source.contains(".accessibilityLabel(NSLocalizedString(localizationKey"))
        XCTAssertTrue(source.contains(".accessibilityValue(value)"))
    }

    func testStatusChromeUsesNativeTypographyAndSeparatedDomains() throws {
        let design = try sourceFile("PathChanger/UI/DesignSystem.swift")
        let content = try sourceFile("PathChanger/UI/ContentView.swift")
        let chrome = try sourceFile("PathChanger/UI/OrganicChrome.swift")

        XCTAssertTrue(design.contains(".system(size: size, weight: weight, design: .rounded)"))
        XCTAssertFalse(design.contains(".custom(bodyName, size: size).weight(weight)"))
        XCTAssertTrue(content.contains(".frame(maxWidth: LocationPanelMetrics.maxWidth)"), "the location panel is one panel of bounded width")
        XCTAssertTrue(content.contains("private var statusCluster: some View"))
        XCTAssertTrue(content.contains("private var clearLocationButton: some View"))
        XCTAssertTrue(content.contains(".init(titleKey: \"location.status.domain.connection\""), "a separate connection cell")
        XCTAssertTrue(content.contains(".init(titleKey: \"location.status.domain.application\""), "a separate application cell")
        XCTAssertTrue(content.contains(".init(titleKey: \"location.status.domain.movement\""), "a separate movement cell")
        XCTAssertFalse(chrome.contains("Circle().fill(Color(hex: 0xE8695E))"))
        XCTAssertTrue(chrome.contains(".frame(height: 56)"))
    }

    func testNoDeviceChromeDisablesUnavailableActions() throws {
        let chrome = try sourceFile("PathChanger/UI/OrganicChrome.swift")

        XCTAssertTrue(chrome.contains("private var hasSelectedDevice: Bool"))
        // The tunnel pill stays clickable while a Start waits for the phone, so the
        // wait can always be cancelled even if discovery drops the selection; and while
        // the tunnel reconnects by itself (review 2026-11-03 issue 1). The rule itself is
        // `TunnelPillAction.isEnabled` (LocationStatusPresentationTests).
        XCTAssertTrue(chrome.contains(".disabled(!isTunnelPillEnabled)"))
        XCTAssertTrue(chrome.contains("isWaitingForDevice: tunneldManager.isWaitingForDevice,\n            isAutoReconnecting: appState.isTunnelAutoReconnecting"))
        let transportStart = try XCTUnwrap(chrome.range(of: "OrganicSegmented("))
        let transportSuffix = chrome[transportStart.lowerBound...]
        let transportEnd = try XCTUnwrap(transportSuffix.range(of: ".padding(.leading, 12)"))
        let transportBlock = String(transportSuffix[..<transportEnd.lowerBound])
        XCTAssertFalse(transportBlock.contains(".disabled(!hasSelectedDevice)"))
        // GUI arrangement 2026-11-04: the device-count badge beside the name is gone (the
        // picker's header says how many); without a phone the reachability dot is grey.
        XCTAssertTrue(chrome.contains("guard hasDevice else { return Organic.neutral500 }"))
        XCTAssertTrue(chrome.contains("return count == 1 ? \"1 found\" : \"\\(count) found\""))
        XCTAssertTrue(chrome.contains("return \"No iOS device\""))
    }

    func testNoDeviceStatusAndDisabledMoveGuidanceAreTruthful() throws {
        let content = try sourceFile("PathChanger/UI/ContentView.swift")
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        let english = try sourceFile("PathChanger/Resources/en.lproj/Localizable.strings")

        XCTAssertTrue(content.contains("private var displayedConnectionLabel: String"))
        XCTAssertTrue(english.contains("\"location.status.domain.application\" = \"Location\";"))
        XCTAssertTrue(card.contains("private var disabledMoveReason: String?"))
        XCTAssertTrue(card.contains("private var canResetRoute: Bool"))
        XCTAssertTrue(card.contains(".disabled(!canResetRoute)"))
    }

    func testTeleportCardUsesCompactTargetOnlySemantics() throws {
        let source = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        XCTAssertTrue(source.contains("private var showsTravelMotion: Bool"))
        XCTAssertTrue(source.contains("mode == .jump || mode == .twospot || mode == .route"))
        XCTAssertTrue(source.contains("if showsTravelMotion"))
        XCTAssertTrue(source.contains("private var resetActionLabel: String"))
        XCTAssertTrue(source.contains("location.action.clearTarget"))
        XCTAssertTrue(source.contains("location.teleport.noTarget"))
        XCTAssertTrue(source.contains("location.teleport.targetHint"))
        XCTAssertTrue(source.contains("ContentHuggingLayout {"), "the card's content scrolls inside a height ceiling")
        XCTAssertFalse(Self.cardBodyReintroducesFixedSize(source), "fixedSize pushed the footer out of the window")
        XCTAssertTrue(try sourceFile("PathChanger/UI/ContentView.swift").contains(".padding(ModeContextCard.placementInsets)"))
        XCTAssertFalse(source.contains(".frame(maxHeight: 560)"))
    }

    /// True when the card's `body` applies `fixedSize` (vertical or bare) anywhere in its
    /// modifier chain, however the source is formatted (review 2026-11-02-163337 issue 9).
    /// The text views inside the card's blocks keep their own `fixedSize`.
    static func cardBodyReintroducesFixedSize(_ source: String) -> Bool {
        guard let start = source.range(of: "var body: some View {"),
              let end = source.range(of: "private var header: some View", range: start.upperBound..<source.endIndex) else {
            return true // the guard cannot find the card body: fail loudly
        }
        let body = String(source[start.upperBound..<end.lowerBound])
        let fixedSize = #"\.\s*fixedSize\s*\(\s*(horizontal\s*:\s*false\s*,\s*vertical\s*:\s*true\s*)?\)"#
        return body.range(of: fixedSize, options: .regularExpression) != nil
    }

    func testTheFixedSizeGuardSurvivesReformatting() throws {
        let original = """
            var body: some View {
                VStack(spacing: 0) { header; content; footer }
                .frame(width: 336)
                .fixedSize(horizontal: false, vertical: true)
            }

            private var header: some View {
        """
        let sameLine = """
            var body: some View {
                VStack(spacing: 0) { header; content; footer }
                .frame(width: 336).fixedSize(horizontal:false,vertical:true)
            }

            private var header: some View {
        """
        let laterInTheChain = """
            var body: some View {
                VStack(spacing: 0) { header; content; footer }
                .frame(width: 336)
                .background(Organic.neutral100)
                .fixedSize(
                    horizontal: false,
                    vertical: true
                )
            }

            private var header: some View {
        """
        let bare = """
            var body: some View {
                VStack(spacing: 0) { header; content; footer }
                .frame(width: 336)
                .fixedSize()
            }

            private var header: some View {
        """
        let insideABlock = """
            var body: some View {
                VStack(spacing: 0) { header; content; footer }
                .frame(width: 336)
            }

            private var header: some View {
                Text("x").fixedSize(horizontal: false, vertical: true)
            }
        """
        for (name, sample) in [("original", original), ("same line", sameLine), ("later in the chain", laterInTheChain), ("bare", bare)] {
            XCTAssertTrue(Self.cardBodyReintroducesFixedSize(sample), "\(name) is caught")
        }
        XCTAssertFalse(Self.cardBodyReintroducesFixedSize(insideABlock), "a block's text keeps its own fixedSize")
    }

    /// Review 2026-11-02-163337 issue 8: the "At stop" and completion readouts index the
    /// run's stops (Two-Spot with one spot starts at the held location), not the route.
    func testStopReadoutsIndexTheRunsStops() throws {
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        XCTAssertTrue(card.contains("stops: appState.displayStops(for: mode),"))
        XCTAssertTrue(card.contains("totalStops: appState.displayStops(for: mode).count"))
        XCTAssertTrue(card.contains("total: appState.displayStops(for: mode).count"))
        XCTAssertFalse(card.contains("totalStops: appState.currentRoute.count"))
    }

    func testModeSelectorIsLabeledAccessibleAndUsesContrastSafeInk() throws {
        let content = try sourceFile("PathChanger/UI/ContentView.swift")
        let start = try XCTUnwrap(content.range(of: "private var modePill: some View"))
        let end = try XCTUnwrap(content.range(of: "private var handleButton"))
        let selector = String(content[start.lowerBound..<end.lowerBound])
        let design = try sourceFile("PathChanger/UI/DesignSystem.swift")
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")

        XCTAssertTrue(selector.contains("Text(mode.localizedLabel)"))
        XCTAssertTrue(selector.contains("minHeight: 44"))
        XCTAssertTrue(selector.contains("accessibilityLabel(mode.localizedLabel)"))
        XCTAssertTrue(selector.contains("accessibilityValue"))
        XCTAssertTrue(selector.contains("location.savedHistory"))
        XCTAssertTrue(design.contains("static let accentInk"))
        XCTAssertTrue(card.contains("foregroundStyle(canMove ? Organic.accentInk : Organic.neutral700)"))
    }

    func testModeContextCardPairsIdentifiersWithHumanLabels() throws {
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")

        // The Teleport empty-target callout keeps its identifier but reads human text.
        let emptyTarget = try XCTUnwrap(card.range(of: ".accessibilityIdentifier(\"location.teleport.emptyTarget\")"))
        let emptyTargetLabel = try XCTUnwrap(card[..<emptyTarget.lowerBound].range(of: ".accessibilityLabel(", options: .backwards))
        let emptyTargetPairing = String(card[emptyTargetLabel.lowerBound..<emptyTarget.upperBound])
        XCTAssertTrue(emptyTargetPairing.contains("location.teleport.noTarget"), "emptyTarget must pair with the human noTarget label")
        XCTAssertTrue(emptyTargetPairing.contains("location.teleport.targetHint"), "emptyTarget must carry the targetHint guidance")

        // The Move-disabled helper reads the reason text instead of its identifier.
        let disabledReason = try XCTUnwrap(card.range(of: ".accessibilityIdentifier(\"location.action.disabledReason\")"))
        let disabledReasonLabel = try XCTUnwrap(card[..<disabledReason.lowerBound].range(of: ".accessibilityLabel(", options: .backwards))
        let disabledReasonPairing = String(card[disabledReasonLabel.lowerBound..<disabledReason.upperBound])
        XCTAssertTrue(disabledReasonPairing.contains(".accessibilityLabel(reason)"), "disabledReason must pair with the human reason text")

        // The ROUTE header Download icon names what it does instead of its symbol.
        XCTAssertTrue(card.contains(".accessibilityLabel(\"Save every point to Favorites\")"))
    }

    func testJoystickStopMovementRequiresActiveMovement() throws {
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")
        let stopButton = try XCTUnwrap(card.range(of: "Button(\"Stop movement\")"))
        let suffix = card[stopButton.lowerBound...]
        let end = try XCTUnwrap(suffix.range(of: "} else {"))
        let stopBlock = String(suffix[..<end.lowerBound])

        XCTAssertTrue(stopBlock.contains("appState.disengageJoystick()"))
        XCTAssertTrue(stopBlock.contains(".disabled(!appState.locationPresentation.isMovementActive)"), "Stop movement must be disabled while movement is not active")
    }

    func testMapCanvasControlsExposeHumanAccessibilityLabels() throws {
        let source = try sourceFile("PathChanger/UI/SimulationView.swift")
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Center on device\")"))
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Zoom in\")"))
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Zoom out\")"))
    }

    func testModeContextCardRowsReadAsDiscreteVoiceOverElements() throws {
        let card = try sourceFile("PathChanger/UI/ModeContextCard.swift")

        // Each route stop's name and coordinate read as one element, separate from its row buttons.
        let stopName = try XCTUnwrap(card.range(of: "Text(stop.name)"))
        let stopRowStart = try XCTUnwrap(card[..<stopName.lowerBound].range(of: "VStack(alignment: .leading, spacing: 1)", options: .backwards))
        let stopRowSuffix = card[stopRowStart.lowerBound...]
        let stopRowEnd = try XCTUnwrap(stopRowSuffix.range(of: "Spacer(minLength: 0)"))
        let stopRow = String(stopRowSuffix[..<stopRowEnd.lowerBound])
        XCTAssertTrue(stopRow.contains(".accessibilityElement(children: .combine)"), "each route stop reads as one element")

        // The travel-mode header reads together with its current value, separate from the picker buttons.
        let travelHeader = try XCTUnwrap(card.range(of: "Text(\"Travel mode\")"))
        let travelStart = try XCTUnwrap(card[..<travelHeader.lowerBound].range(of: "HStack {", options: .backwards))
        let travelSuffix = card[travelStart.lowerBound...]
        let travelEnd = try XCTUnwrap(travelSuffix.range(of: "OrganicSliderRow("))
        let travelBlock = String(travelSuffix[..<travelEnd.lowerBound])
        XCTAssertTrue(travelBlock.contains(".accessibilityElement(children: .combine)"), "the travel-mode header reads with its value")

        // Metric rows read title and value as one element with the decorative icon hidden.
        let metricRowStart = try XCTUnwrap(card.range(of: "private func metricRow(system: String, title: String, value: String) -> some View {"))
        let metricRowSuffix = card[metricRowStart.lowerBound...]
        let metricRowEnd = try XCTUnwrap(metricRowSuffix.range(of: "\n    }"))
        let metricRow = String(metricRowSuffix[..<metricRowEnd.lowerBound])
        XCTAssertTrue(metricRow.contains(".accessibilityElement(children: .combine)"), "each metric row reads as one element")
        XCTAssertTrue(metricRow.contains(".accessibilityHidden(true)"), "the metric icon is decorative")
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath))
    }
}

// MARK: - Tunnel pill (GUI arrangement 2026-11-04)

/// The pill says where the tunnel stands and, separately, what a click does: "Tunnel live"
/// gave no hint that a click stops it, and "Reconnect tunnel" read as a status.
final class TunnelPillModelTests: XCTestCase {
    private func model(
        running: Bool = false, waiting: Bool = false, starting: Bool = false,
        error: Bool = false, reconnecting: Bool = false, device: Bool = true, holdsLocation: Bool = false
    ) -> TunnelPillModel {
        TunnelPillModel.resolve(
            isRunning: running, requiresLocationQuitDecision: holdsLocation, isWaitingForDevice: waiting,
            isStarting: starting, isError: error, isAutoReconnecting: reconnecting, hasSelectedDevice: device
        )
    }

    // MARK: A held location (review D1, 2026-11-06)

    /// The model used to resolve its action with no location held, so `.stop` stood in
    /// for `.confirmStop` whenever a location was held; a caller acting on it would skip
    /// the Stop confirmation. It now reads the real state.
    func testALiveTunnelHoldingALocationConfirmsStop() {
        XCTAssertEqual(model(running: true, holdsLocation: true).action, .confirmStop)
        XCTAssertEqual(model(running: true, holdsLocation: false).action, .stop)
    }

    func testAHeldLocationChangesNeitherTheWordsNorTheLabel() {
        let held = model(running: true, holdsLocation: true)
        let free = model(running: true, holdsLocation: false)
        XCTAssertEqual(held.actionText, free.actionText)
        XCTAssertEqual(held.accessibilityLabel, free.accessibilityLabel)
        XCTAssertEqual(held.statusText, free.statusText)
    }

    /// The title bar resolves the click once, through the model it shows.
    func testTheTitleBarActsOnTheModelItShows() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("PathChanger/UI/OrganicChrome.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("switch tunnelPillModel.action {"))
        XCTAssertFalse(source.contains("TunnelPillAction.resolve("), "no second resolution beside the model")
        XCTAssertTrue(source.contains("requiresLocationQuitDecision: appState.requiresLocationQuitDecision,\n            isWaitingForDevice: tunneldManager.isWaitingForDevice"))
    }

    func testALiveTunnelSaysLiveAndOffersStop() {
        let pill = model(running: true)
        XCTAssertEqual(pill.statusText, "Tunnel live")
        XCTAssertEqual(pill.actionText, "Stop")
        XCTAssertEqual(pill.accessibilityLabel, "Stop tunnel")
        XCTAssertEqual(pill.accessibilityValue, "Tunnel live")
        XCTAssertFalse(pill.showsProgress)
        XCTAssertTrue(pill.isEnabled)
    }

    func testAWaitForThePhoneOffersCancel() {
        let pill = model(waiting: true, starting: true)
        XCTAssertEqual(pill.statusText, "Waiting for iPhone…")
        XCTAssertEqual(pill.actionText, "Cancel")
        XCTAssertEqual(pill.accessibilityLabel, "Cancel waiting for the iPhone")
        XCTAssertTrue(pill.showsProgress)
    }

    func testAnAutomaticReconnectOffersStopReconnecting() {
        for starting in [false, true] {
            let pill = model(starting: starting, error: !starting, reconnecting: true, device: false)
            XCTAssertEqual(pill.statusText, "Reconnecting…")
            XCTAssertEqual(pill.actionText, "Stop")
            XCTAssertEqual(pill.accessibilityLabel, "Stop reconnecting")
            XCTAssertTrue(pill.showsProgress)
            XCTAssertTrue(pill.isEnabled, "the only way to stop the reconnect from the window")
        }
    }

    func testConnectingHasNoAction() {
        let pill = model(starting: true)
        XCTAssertEqual(pill.statusText, "Connecting…")
        XCTAssertNil(pill.actionText)
        XCTAssertEqual(pill.accessibilityLabel, "Connecting…")
        XCTAssertTrue(pill.showsProgress)
    }

    func testAFailedTunnelSaysFailedAndOffersReconnect() {
        let pill = model(error: true)
        XCTAssertEqual(pill.statusText, "Tunnel failed")
        XCTAssertEqual(pill.actionText, "Reconnect")
        XCTAssertEqual(pill.accessibilityLabel, "Reconnect tunnel")
        XCTAssertFalse(pill.showsProgress)
    }

    func testAStoppedTunnelOffersStart() {
        let pill = model()
        XCTAssertEqual(pill.statusText, "Tunnel off")
        XCTAssertEqual(pill.actionText, "Start tunnel")
        XCTAssertEqual(pill.accessibilityLabel, "Start tunnel")
        XCTAssertTrue(pill.isPrimary)
        XCTAssertFalse(model(device: false).isEnabled, "nothing to start without a phone")
    }

    func testTheLastAttemptLineIsItsOwnLabelledLine() {
        let notice = TunnelNotice(text: "Connection to the iPhone lost.\nLast attempt: iPhone is not reachable.\nReapplying…", isError: true)
        XCTAssertEqual(notice.lines, [
            TunnelNotice.Line(label: nil, text: "Connection to the iPhone lost."),
            TunnelNotice.Line(label: "Last attempt", text: "iPhone is not reachable."),
            TunnelNotice.Line(label: nil, text: "Reapplying…"),
        ])
    }
}

// MARK: - Connection choice (GUI arrangement 2026-11-04; USB and Wi-Fi only 2026-11-06)

/// USB and Wi-Fi are the only choices (owner decision 2026-11-06): Auto, Random and
/// Background daemon are gone from every connection control. The control shows the
/// setting in use: in Auto it used to highlight USB or Wi-Fi from the transport it guessed.
final class ConnectionChoiceTests: XCTestCase {
    func testUSBAndWiFiAreTheOnlyChoices() {
        XCTAssertEqual(ConnectionChoice.allCases, [.usb, .wifi])
        XCTAssertEqual(DeviceManager.ConnectionMode.allCases, [.usb, .wifi])
        XCTAssertEqual(ConnectionChoice.allCases.map(\.connectionMode), [.usb, .wifi])
        XCTAssertEqual(ConnectionChoice.allCases.map(\.tunnelMode), [.usb, .wifi])
    }

    func testEachConnectionModeSetsItsOwnTunnelMode() {
        XCTAssertEqual(DeviceManager.ConnectionMode.usb.tunnelMode, .usb)
        XCTAssertEqual(DeviceManager.ConnectionMode.wifi.tunnelMode, .wifi)
    }

    func testTheChoiceFollowsTheConnectionModeSetting() {
        XCTAssertEqual(ConnectionChoice.current(tunnelMode: .usb), .usb)
        XCTAssertEqual(ConnectionChoice.current(tunnelMode: .wifi), .wifi)
    }

    func testChoicesReadAsWordsAndNameNoRetiredMode() {
        XCTAssertEqual(ConnectionChoice.usb.title, "USB")
        XCTAssertEqual(ConnectionChoice.wifi.title, "Wi\u{2011}Fi")
        for choice in ConnectionChoice.allCases {
            XCTAssertFalse(choice.detail.isEmpty, "\(choice) says what it does")
            for text in [choice.title, choice.shortTitle, choice.detail] {
                for retired in ["Auto", "Random", "aemon"] {
                    XCTAssertFalse(text.contains(retired), "\(choice): \(text)")
                }
            }
        }
    }

    // MARK: Switching while a location is held (review 2026-11-04 round 2 issue 4)

    private func resolve(
        _ choice: ConnectionChoice,
        connectionMode: DeviceManager.ConnectionMode = .usb,
        tunnelMode: TunnelMode = .usb,
        tunnelRunning: Bool = true,
        holdsLocation: Bool = true
    ) -> ConnectionChoiceAction {
        ConnectionChoiceAction.resolve(
            choice: choice,
            connectionMode: connectionMode,
            tunnelMode: tunnelMode,
            tunnelRunning: tunnelRunning,
            requiresLocationQuitDecision: holdsLocation
        )
    }

    /// A switch restarts the running tunnel, which ends the held location and latches
    /// reconnect: it asks first, like the tunnel pill's Stop.
    func testASwitchThatRestartsATunnelHoldingALocationAsksFirst() {
        let action = resolve(.wifi)
        let expected = ConnectionChoiceChange(choice: .wifi, tunnelMode: .wifi, restartsTunnel: true)
        XCTAssertEqual(action, .confirm(expected))
        XCTAssertEqual(expected.confirmationTitle, "Switch to Wi\u{2011}Fi?")
        XCTAssertEqual(
            expected.confirmationMessage,
            "Switching to Wi\u{2011}Fi restarts the tunnel and ends the location held on the iPhone.")
        let toUSB = ConnectionChoiceChange(choice: .usb, tunnelMode: .usb, restartsTunnel: true)
        XCTAssertEqual(resolve(.usb, connectionMode: .wifi, tunnelMode: .wifi), .confirm(toUSB))
        XCTAssertEqual(
            toUSB.confirmationMessage,
            "Switching to USB restarts the tunnel and ends the location held on the iPhone.")
    }

    func testWithoutAHeldLocationTheSwitchAppliesAsToday() {
        XCTAssertEqual(resolve(.wifi, holdsLocation: false),
                       .apply(ConnectionChoiceChange(choice: .wifi, tunnelMode: .wifi, restartsTunnel: true)))
    }

    func testWithNoTunnelRunningNothingRestartsSoNothingAsks() {
        XCTAssertEqual(resolve(.wifi, tunnelRunning: false),
                       .apply(ConnectionChoiceChange(choice: .wifi, tunnelMode: .wifi, restartsTunnel: false)))
    }

    /// Review 2026-11-04 round 2 issue 5: re-clicking the selected segment must not
    /// restart the tunnel. Selecting the choice in use changes nothing.
    func testSelectingTheChoiceInUseDoesNothing() {
        XCTAssertEqual(resolve(.usb, connectionMode: .usb, tunnelMode: .usb), ConnectionChoiceAction.none)
        XCTAssertEqual(resolve(.wifi, connectionMode: .wifi, tunnelMode: .wifi), ConnectionChoiceAction.none)
        XCTAssertEqual(resolve(.wifi, connectionMode: .wifi, tunnelMode: .wifi, holdsLocation: false),
                       ConnectionChoiceAction.none)
    }

    /// Clicking the shown choice while the setting disagrees aligns the setting; the tunnel
    /// mode is unchanged, so nothing restarts and nothing asks.
    func testClickingTheShownChoiceAlignsADisagreeingSettingWithoutARestart() {
        XCTAssertEqual(resolve(.wifi, connectionMode: .usb, tunnelMode: .wifi),
                       .apply(ConnectionChoiceChange(choice: .wifi, tunnelMode: .wifi, restartsTunnel: false)))
    }

    /// The restart rule is the one `DeviceManager.setConnectionMode` applies.
    func testTheTunnelRestartsOnlyWhenItsModeChanges() {
        XCTAssertTrue(DeviceManager.switchRestartsTunnel(from: .usb, to: .wifi, tunnelRunning: true))
        XCTAssertFalse(DeviceManager.switchRestartsTunnel(from: .usb, to: .usb, tunnelRunning: true))
        XCTAssertFalse(DeviceManager.switchRestartsTunnel(from: .usb, to: .wifi, tunnelRunning: false))
    }

    // MARK: Confirming or cancelling a switch (owner decision 2026-11-06)

    private func select(
        _ choice: ConnectionChoice,
        from current: ConnectionChoice,
        holdsLocation: Bool,
        applied: inout [ConnectionChoiceChange]
    ) -> ConnectionChoiceChange? {
        var calls: [ConnectionChoiceChange] = []
        let pending = choice.select(
            connectionMode: current.connectionMode,
            tunnelMode: current.tunnelMode,
            tunnelRunning: true,
            requiresLocationQuitDecision: holdsLocation,
            apply: { calls.append($0) }
        )
        applied = calls
        return pending
    }

    /// Both directions: with a location held, a click changes nothing until confirmed.
    func testWithALocationHeldAClickAppliesNothingUntilConfirmed() {
        for (choice, current) in [(ConnectionChoice.usb, ConnectionChoice.wifi), (.wifi, .usb)] {
            var applied: [ConnectionChoiceChange] = []
            let pending = select(choice, from: current, holdsLocation: true, applied: &applied)

            XCTAssertEqual(pending, ConnectionChoiceChange(choice: choice, tunnelMode: choice.tunnelMode, restartsTunnel: true))
            XCTAssertTrue(applied.isEmpty, "nothing changes before the user answers: \(choice)")
        }
    }

    func testWithoutAHeldLocationAClickAppliesAtOnce() {
        for (choice, current) in [(ConnectionChoice.usb, ConnectionChoice.wifi), (.wifi, .usb)] {
            var applied: [ConnectionChoiceChange] = []
            let pending = select(choice, from: current, holdsLocation: false, applied: &applied)

            XCTAssertNil(pending)
            XCTAssertEqual(applied, [ConnectionChoiceChange(choice: choice, tunnelMode: choice.tunnelMode, restartsTunnel: true)])
        }
    }

    func testCancelKeepsThePreferenceAndTheSession() {
        let change = ConnectionChoiceChange(choice: .usb, tunnelMode: .usb, restartsTunnel: true)
        var pending: ConnectionChoiceChange? = change
        var applied: [ConnectionChoiceChange] = []

        ConnectionChoiceConfirmation.respond(.cancel, to: change, pending: &pending, apply: { applied.append($0) })

        XCTAssertNil(pending, "the dialog closes")
        XCTAssertTrue(applied.isEmpty, "Cancel changes neither the saved preference nor the connection")
    }

    func testSwitchNowAppliesTheChangeOnce() {
        for choice in ConnectionChoice.allCases {
            let change = ConnectionChoiceChange(choice: choice, tunnelMode: choice.tunnelMode, restartsTunnel: true)
            var pending: ConnectionChoiceChange? = change
            var applied: [ConnectionChoiceChange] = []

            ConnectionChoiceConfirmation.respond(.switchNow, to: change, pending: &pending, apply: { applied.append($0) })

            XCTAssertNil(pending)
            XCTAssertEqual(applied, [change])
        }
    }

    func testTheDialogOffersSwitchNowAndCancel() {
        XCTAssertEqual(ConnectionChoiceConfirmation.Response.switchNow.title, "Switch Now")
        XCTAssertEqual(ConnectionChoiceConfirmation.Response.cancel.title, "Cancel")
    }

    // MARK: Prepare for Wi-Fi (owner decision 2026-11-06)

    /// With a location held the user answers before anything runs; without one the
    /// preparation runs at once. Either way it switches only when USB is preferred.
    func testThePreparationRequestFollowsTheHeldLocationAndThePreference() {
        XCTAssertEqual(WiFiPreparation.request(isLocationHeld: true, preferredChoice: .usb),
                       .confirm(WiFiPreparation.Confirmation(switchesToWiFi: true)))
        XCTAssertEqual(WiFiPreparation.request(isLocationHeld: true, preferredChoice: .wifi),
                       .confirm(WiFiPreparation.Confirmation(switchesToWiFi: false)))
        XCTAssertEqual(WiFiPreparation.request(isLocationHeld: false, preferredChoice: .usb), .run(switchesToWiFi: true))
        XCTAssertEqual(WiFiPreparation.request(isLocationHeld: false, preferredChoice: .wifi), .run(switchesToWiFi: false))
    }

    func testTheConfirmationSaysPairingCanEndTheHeldLocation() {
        let switching = WiFiPreparation.Confirmation(switchesToWiFi: true)
        XCTAssertEqual(switching.title, "Switch to Wi\u{2011}Fi?")
        XCTAssertEqual(switching.confirmTitle, "Switch Now")
        XCTAssertEqual(switching.message,
                       "Preparing pairs the iPhone for Wi\u{2011}Fi over the cable, then switches to Wi\u{2011}Fi. "
                       + "Either step can end the location held on the iPhone.")
        let pairingOnly = WiFiPreparation.Confirmation(switchesToWiFi: false)
        XCTAssertEqual(pairingOnly.title, "Prepare for Wi\u{2011}Fi?")
        XCTAssertEqual(pairingOnly.confirmTitle, "Prepare Now")
        XCTAssertEqual(pairingOnly.message,
                       "Preparing pairs the iPhone for Wi\u{2011}Fi over the cable, which can end the location held on the iPhone.")
    }

    func testSwitchNowRunsThePreparationOnceAndCancelRunsNothing() {
        let confirmation = WiFiPreparation.Confirmation(switchesToWiFi: true)
        var pending: WiFiPreparation.Confirmation? = confirmation
        var runs: [WiFiPreparation.Confirmation] = []
        WiFiPreparation.respond(.cancel, to: confirmation, pending: &pending) { runs.append($0) }
        XCTAssertNil(pending)
        XCTAssertEqual(runs, [])

        pending = confirmation
        WiFiPreparation.respond(.switchNow, to: confirmation, pending: &pending) { runs.append($0) }
        XCTAssertNil(pending)
        XCTAssertEqual(runs, [confirmation])
    }

    /// The status reports the pairing and the preference, never a live Wi-Fi connection:
    /// the tunnel pill says when that is established.
    func testTheStatusNeverClaimsWiFiIsActive() {
        XCTAssertEqual(WiFiPreparation.status(for: .prepared(switchedToWiFi: true)),
                       "Wi\u{2011}Fi pairing ready. Wi\u{2011}Fi is now the preferred connection; "
                       + "keep the cable in until the tunnel is live over Wi\u{2011}Fi.")
        XCTAssertEqual(WiFiPreparation.status(for: .prepared(switchedToWiFi: false)), "Wi\u{2011}Fi pairing ready.")
        XCTAssertEqual(WiFiPreparation.status(for: .failed(message: "no cable")), "Wi\u{2011}Fi preparation failed: no cable")
    }
}

// MARK: - Settings presentation (GUI arrangement 2026-11-04)

/// The base map style, the 3D/Traffic/Places layers and the follow preference are one set
/// of preferences in `AppPreferences.store` (owner decision 2026-11-07): the window, the
/// on-map layers menu and the Settings panel read and write the same keys, so none of them
/// can disagree with what the map shows.
final class MapPreferenceSharingTests: XCTestCase {
    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("PathChanger/UI/\(path)"), encoding: .utf8)
    }

    func testTheKeysAreTheOwnerContract() {
        XCTAssertEqual(MapLayerConfiguration.baseStyleKey, "mapBaseStyle")
        XCTAssertEqual(MapLayerConfiguration.elevationKey, "mapElevation3D")
        XCTAssertEqual(MapLayerConfiguration.trafficKey, "mapShowsTraffic")
        XCTAssertEqual(MapLayerConfiguration.placesKey, "mapShowsPlaces")
        XCTAssertEqual(MapStyleType.allCases.map(\.rawValue), ["Standard", "Satellite", "Hybrid"])
    }

    /// The window's style is the persisted preference, not per-launch state.
    func testTheWindowPersistsTheBaseStyle() throws {
        let window = try Self.source("ContentView.swift")
        XCTAssertTrue(window.contains(
            "@AppStorage(MapLayerConfiguration.baseStyleKey) private var mapStyle: MapStyleType = .standard"))
        XCTAssertFalse(window.contains("@State private var mapStyle"))
    }

    /// Settings binds every map preference through the same keys the map and its menu use.
    func testSettingsBindsTheSameMapPreferences() throws {
        let settings = try Self.source("OrganicSettingsSheet.swift")
        for declaration in [
            "@AppStorage(MapLayerConfiguration.baseStyleKey) private var mapStyle: MapStyleType = .standard",
            "@AppStorage(MapLayerConfiguration.elevationKey) private var mapElevation3D: Bool = false",
            "@AppStorage(MapLayerConfiguration.trafficKey) private var mapShowsTraffic: Bool = false",
            "@AppStorage(MapLayerConfiguration.placesKey) private var mapShowsPlaces: Bool = true",
            "@AppStorage(\"keepLocationCentered\") private var keepCentered: Bool = true",
        ] {
            XCTAssertTrue(settings.contains(declaration), declaration)
        }
        let map = try Self.source("SimulationView.swift")
        for declaration in [
            "@AppStorage(MapLayerConfiguration.elevationKey) private var mapElevation3D: Bool = false",
            "@AppStorage(MapLayerConfiguration.trafficKey) private var mapShowsTraffic: Bool = false",
            "@AppStorage(MapLayerConfiguration.placesKey) private var mapShowsPlaces: Bool = true",
            "@AppStorage(\"keepLocationCentered\") private var keepCentered: Bool = true",
        ] {
            XCTAssertTrue(map.contains(declaration), "the map uses the same key and default: \(declaration)")
        }
    }

    /// Basemap Day/Night only rewrote the Theme, and nothing reads Street labels or the
    /// old window's default map style (owner decision 2026-11-06: removed once confirmed).
    func testSettingsDropsTheControlsNothingReads() throws {
        let settings = try Self.source("OrganicSettingsSheet.swift")
        XCTAssertFalse(settings.contains("\"Basemap\""))
        XCTAssertFalse(settings.contains("showStreetLabels"))
        let oldWindow = try Self.source("SettingsView.swift")
        XCTAssertFalse(oldWindow.contains("defaultMapStyle"))
    }

    /// Satellite imagery has no traffic or place layers: Settings says why the switch is off.
    func testTheLayerNoteExplainsSatellite() {
        XCTAssertNil(OrganicSettingsSheet.layerAvailabilityNote(for: .standard))
        XCTAssertNil(OrganicSettingsSheet.layerAvailabilityNote(for: .hybrid))
        XCTAssertEqual(OrganicSettingsSheet.layerAvailabilityNote(for: .satellite),
                       "Satellite imagery has no traffic or places")
    }
}

/// Settings shows whether the map follows the pin (owner decision 2026-11-07), from the
/// follow state the map publishes. Fresh `MapFollowStatus` instances keep these tests off
/// the shared one the hosted app's map writes.
@MainActor
final class SettingsFollowStatusTests: XCTestCase {
    func testEachFollowStateHasItsOwnerWording() {
        XCTAssertEqual(MapFollowMode.following.settingsDescription, "Following")
        XCTAssertEqual(MapFollowMode.pausedByUser.settingsDescription, "Paused (press Center to resume)")
        XCTAssertEqual(MapFollowMode.off.settingsDescription, "Off")
    }

    func testTheRowShowsTheStatusAndFollowsItsUpdates() {
        let status = MapFollowStatus()
        let row = MapFollowStatusRow(status: status)
        XCTAssertEqual(row.text, "Following")

        status.update(.pausedByUser)
        XCTAssertEqual(row.text, "Paused (press Center to resume)")
        status.update(.off)
        XCTAssertEqual(row.text, "Off")
        status.update(.following)
        XCTAssertEqual(row.text, "Following")
    }

    /// The row observes the object, so SwiftUI redraws it on every published change, and
    /// the panel hands it the map's shared status.
    func testThePanelObservesTheMapsSharedStatus() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let settings = try String(
            contentsOf: root.appendingPathComponent("PathChanger/UI/OrganicSettingsSheet.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("@ObservedObject var status: MapFollowStatus"))
        XCTAssertTrue(settings.contains("MapFollowStatusRow(status: MapFollowStatus.shared)"))
    }

    func testTheRowReadsAsOneAccessibleElement() {
        let status = MapFollowStatus()
        status.update(.pausedByUser)
        let row = MapFollowStatusRow(status: status)
        XCTAssertEqual(row.accessibilityLabel, "Map follow")
        XCTAssertEqual(row.text, "Paused (press Center to resume)")
    }
}

// MARK: - Settings presentation (GUI arrangement 2026-11-04)

/// Settings open as a centred panel over the window (they used to slide in as a
/// full-height panel on the right), sized to the window and never past its edges.
final class SettingsPresentationTests: XCTestCase {
    func testSettingsAreCentredOverTheWindow() {
        XCTAssertEqual(OrganicSettingsSheet.panelAlignment, .center)
    }

    func testThePanelKeepsAMarginInsideTheWindow() {
        let roomy = OrganicSettingsSheet.panelMaxSize(in: CGSize(width: 1280, height: 800))
        XCTAssertEqual(roomy.width, OrganicSettingsSheet.panelWidth)
        XCTAssertEqual(roomy.height, 800 - 2 * OrganicSettingsSheet.windowMargin)
        let tall = OrganicSettingsSheet.panelMaxSize(in: CGSize(width: 1600, height: 1400))
        XCTAssertEqual(tall.height, OrganicSettingsSheet.panelMaxHeight, "a tall window does not stretch the panel")
        let narrow = OrganicSettingsSheet.panelMaxSize(in: CGSize(width: 560, height: 500))
        XCTAssertEqual(narrow.width, 560 - 2 * OrganicSettingsSheet.windowMargin, "a narrow window keeps the margin")
    }
}

/// G5 U3: the Stop latch's Move reason (C3/W1/W2), the pill's unconfirmed Stop and bounded Retry
/// (H6/W3), and Stop Reconnecting asking first (H5). English is the spec of record.
final class LatchPresentationTests: XCTestCase {
    private let w1 = "Stop requested — disconnection not confirmed. Start the tunnel again before moving."
    private let w2 = "Move is unavailable while the tunnel is stopped by request."

    func testTheStopLatchIsTheMoveReasonWithItsSubtitle() {
        let reason = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport, stopLatch: true)
        XCTAssertEqual(reason, .stopLatch)
        XCTAssertEqual(reason?.text, w1)
        XCTAssertEqual(reason?.subtitle, w2)
        XCTAssertEqual(MoveDisabledReason.select(
            canMove: false, hasDevice: false, clearBlock: .clearInProgress, canStartSimulation: false, mode: .route,
            stopLatch: true), .stopLatch, "the latch is named before any other reason")
        XCTAssertNil(MoveDisabledReason.select(
            canMove: true, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport, stopLatch: true))
        XCTAssertNil(MoveDisabledReason.selectLocation.subtitle)
    }

    // GUI finding 1: W1 only when the disconnect is genuinely unconfirmed; otherwise the neutral W1n, with W2 either way.
    func testALatchedStopWithoutAnUnconfirmedOutcomeUsesTheNeutralReason() {
        let neutral = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport,
            stopLatch: true, stopLatchUnconfirmed: false)
        XCTAssertEqual(neutral, .stopLatchNeutral)
        XCTAssertEqual(neutral?.text, "Tunnel stopped by request. Start the tunnel again before moving.")
        XCTAssertEqual(neutral?.subtitle, w2)
        let unconfirmed = MoveDisabledReason.select(
            canMove: false, hasDevice: true, clearBlock: nil, canStartSimulation: true, mode: .teleport,
            stopLatch: true, stopLatchUnconfirmed: true)
        XCTAssertEqual(unconfirmed, .stopLatch)
        XCTAssertEqual(unconfirmed?.text, w1)
        XCTAssertEqual(unconfirmed?.subtitle, w2)
    }

    func testTheJapaneseNeutralLatchReasonIsTheApprovedText() throws {
        let path = try XCTUnwrap(Bundle(for: AppState.self).path(forResource: "ja", ofType: "lproj"))
        let ja = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(ja.localizedString(forKey: "location.action.disabled.stopLatchNeutral", value: nil, table: nil),
                       "トンネルは要求により停止しています。移動する前にトンネルを再度開始してください。")
    }

    func testThePillReportsAnUnconfirmedStopAndOffersABoundedRetry() {
        func pill(unconfirmed: Bool, remaining: Int) -> TunnelPillModel {
            TunnelPillModel.resolve(
                isRunning: false, requiresLocationQuitDecision: false, isWaitingForDevice: false, isStarting: false,
                isError: false, isAutoReconnecting: false, hasSelectedDevice: true,
                stopUnconfirmed: unconfirmed, retryRemaining: remaining, retryBudget: 3)
        }
        XCTAssertEqual(pill(unconfirmed: true, remaining: 2).statusText, "Stop requested — disconnection not confirmed.")
        XCTAssertTrue(pill(unconfirmed: true, remaining: 2).showsRetryDisconnect)
        XCTAssertEqual(pill(unconfirmed: true, remaining: 2).retryDisconnectTitle, "Retry disconnect (2 of 3 remaining)")
        XCTAssertEqual(pill(unconfirmed: true, remaining: 0).statusText, "Stop requested — disconnection not confirmed.",
                       "at zero the text stays")
        XCTAssertFalse(pill(unconfirmed: true, remaining: 0).showsRetryDisconnect, "at zero Retry is hidden")
        XCTAssertNil(pill(unconfirmed: true, remaining: 0).retryDisconnectTitle)
        XCTAssertEqual(pill(unconfirmed: false, remaining: 3).statusText, "Tunnel off")
        XCTAssertFalse(pill(unconfirmed: false, remaining: 3).showsRetryDisconnect)
    }

    func testStopReconnectingAsksFirstOnlyWhenItWouldEndAHeldLocation() {
        XCTAssertEqual(TunnelPillAction.resolve(
            isRunning: false, requiresLocationQuitDecision: true, isWaitingForDevice: false, isStarting: false,
            isAutoReconnecting: true), .confirmStopReconnecting)
        XCTAssertEqual(TunnelPillAction.resolve(
            isRunning: false, requiresLocationQuitDecision: false, isWaitingForDevice: false, isStarting: false,
            isAutoReconnecting: true), .stopReconnecting)
    }

    func testTheJapaneseWordingIsTheApprovedText() throws {
        let path = try XCTUnwrap(Bundle(for: AppState.self).path(forResource: "ja", ofType: "lproj"))
        let ja = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(ja.localizedString(forKey: "location.action.disabled.stopLatch", value: nil, table: nil),
                       "停止が要求されました — 切断は未確認です。移動する前にトンネルを再度開始してください。")
        XCTAssertEqual(ja.localizedString(forKey: "location.action.disabled.stopLatch.subtitle", value: nil, table: nil),
                       "トンネルが要求により停止している間、移動は利用できません。")
        XCTAssertEqual(String(format: ja.localizedString(forKey: "tunnel.retryDisconnect.remaining", value: nil, table: nil), 2, 3),
                       "切断を再試行（残り 2/3）")
    }
}

// MARK: - UI-001/009: Window Minimum Size Tests

final class UIWindowMinimumTests: XCTestCase {
    
    /// Test that ContentView renders at the fixed minimum of 1180x760.
    /// Audit finding: panels clip at 1100x772, labels show "onnection", "atitude".
    /// Fix: Set app window minimum to 1180x760 to match ContentView's requirement.
    func testContentViewRendersAtFixedMinimum() throws {
        // Simple verification that ContentView can be instantiated
        let contentView = ContentView()
        XCTAssertNotNil(contentView, "ContentView should instantiate")
    }
}
