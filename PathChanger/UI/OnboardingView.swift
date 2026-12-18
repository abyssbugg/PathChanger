//
//  OnboardingView.swift
//  PathChanger
//
//  First-run onboarding with dependency validation and setup guidance
//

import SwiftUI
import AppKit

// MARK: - Onboarding State

enum OnboardingStep: Int, CaseIterable {
    case welcome = 0
    case dependencies = 1
    case deviceSetup = 2
    case complete = 3

    var title: String {
        switch self {
        case .welcome: return L10n.text("onboarding.welcome.title", "Welcome to PathChanger")
        case .dependencies: return L10n.text("onboarding.step.dependencies", "System Dependencies")
        case .deviceSetup: return L10n.text("onboarding.step.deviceSetup", "Device Setup")
        case .complete: return L10n.text("onboarding.step.complete", "Ready to Go!")
        }
    }

    var icon: String {
        switch self {
        case .welcome: return "hand.wave.fill"
        case .dependencies: return "checkmark.circle.fill"
        case .deviceSetup: return "iphone.gen3"
        case .complete: return "flag.checkered"
        }
    }
}

// MARK: - Dependency Check Result

struct DependencyCheckResult {
    let python3Installed: Bool
    let pythonVersion: String?
    let pymobiledevice3Installed: Bool
    let pymobiledevice3Version: String?
    let pythonVersionValid: Bool
    let pymobiledevice3VersionValid: Bool
    var pymobiledevice3CapabilitiesMissing: Bool = false

    var allDependenciesMet: Bool {
        python3Installed && pythonVersionValid &&
        pymobiledevice3Installed && pymobiledevice3VersionValid
    }
}

// MARK: - Onboarding View Model

@MainActor
class OnboardingViewModel: ObservableObject {
    @Published var currentStep: OnboardingStep = .welcome
    @Published var dependencyResult: DependencyCheckResult?
    @Published var isCheckingDependencies = false
    @Published var showCopiedToast = false

    struct Pymobiledevice3ProbeEvaluation: Equatable {
        let installed: Bool
        let version: String?
        let valid: Bool
        let capabilitiesMissing: Bool
    }

    /// Primary button title on the dependencies step: localized "Next" once all dependencies pass (AUDIT-17 + BL-036).
    var dependenciesPrimaryButtonTitle: String {
        dependencyResult?.allDependenciesMet == true
            ? L10n.text("onboarding.next", "Next")
            : L10n.text("onboarding.continueAnyway", "Continue Anyway")
    }

    /// Decode and validate the six-capability probe via `SystemDiagnostics.evaluateCapabilityProbeOutput`
    /// so Onboarding and Diagnostics share one probe parser and distinguish missing capabilities from
    /// an outdated version (AUDIT-17 / PR #18 review).
    nonisolated static func evaluatePymobiledevice3Probe(
        _ result: BoundedSeparatedProcessResult
    ) -> Pymobiledevice3ProbeEvaluation {
        guard result.termination == .exited(0) else {
            return Pymobiledevice3ProbeEvaluation(installed: false, version: nil, valid: false, capabilitiesMissing: false)
        }
        switch SystemDiagnostics.evaluateCapabilityProbeOutput(result.stdout) {
        case .unreadable:
            return Pymobiledevice3ProbeEvaluation(installed: false, version: nil, valid: false, capabilitiesMissing: false)
        case .valid(let version):
            return Pymobiledevice3ProbeEvaluation(installed: true, version: version, valid: true, capabilitiesMissing: false)
        case .capabilitiesMissing(let version, let description):
            Logger.debug("pymobiledevice3 validation failed: \(description)", category: .general)
            return Pymobiledevice3ProbeEvaluation(installed: true, version: version, valid: false, capabilitiesMissing: true)
        }
    }

    func nextStep() {
        if let nextStep = OnboardingStep(rawValue: currentStep.rawValue + 1) {
            withAnimation {
                currentStep = nextStep
            }

            if currentStep == .dependencies {
                Task { await checkDependencies() }
            }
        }
    }

    func previousStep() {
        if let prevStep = OnboardingStep(rawValue: currentStep.rawValue - 1) {
            withAnimation {
                currentStep = prevStep
            }
        }
    }

    func checkDependencies() async {
        isCheckingDependencies = true
        defer { isCheckingDependencies = false }

        // Check Python
        var pythonInstalled = false
        var pythonVer: String? = nil
        var pythonValid = false

        do {
            try await PythonPathResolver.validateInstallation()
            pythonInstalled = true

            if let version = await PythonPathResolver.version() {
                pythonVer = version
                // Parse version and validate
                try await PythonPathResolver.checkPythonVersion()
                pythonValid = true
            }
        } catch {
            Logger.debug("Python validation failed: \(error)", category: .general)
        }

        // Check pymobiledevice3
        var pmd3Installed = false
        var pmd3Ver: String? = nil
        var pmd3Valid = false
        var pmd3CapabilitiesMissing = false

        if pythonInstalled {
            let probeResult = await PythonPathResolver.probeRunner(
                PythonPathResolver.path,
                ["-c", PythonPathResolver.pymobiledevice3CapabilityProbeScript],
                5
            )
            let evaluated = Self.evaluatePymobiledevice3Probe(probeResult)
            pmd3Installed = evaluated.installed
            pmd3Ver = evaluated.version
            pmd3Valid = evaluated.valid
            pmd3CapabilitiesMissing = evaluated.capabilitiesMissing
        }

        dependencyResult = DependencyCheckResult(
            python3Installed: pythonInstalled,
            pythonVersion: pythonVer,
            pymobiledevice3Installed: pmd3Installed,
            pymobiledevice3Version: pmd3Ver,
            pythonVersionValid: pythonValid,
            pymobiledevice3VersionValid: pmd3Valid,
            pymobiledevice3CapabilitiesMissing: pmd3CapabilitiesMissing
        )
    }

    func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        withAnimation {
            showCopiedToast = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation {
                self.showCopiedToast = false
            }
        }
    }

    func completeOnboarding() {
        AppPreferences.store.set(true, forKey: "onboardingCompleted")
        AppPreferences.store.set(Date(), forKey: "onboardingCompletedDate")
    }
}

// MARK: - Onboarding View

struct OnboardingView: View {
    @StateObject private var viewModel: OnboardingViewModel
    @Environment(\.dismiss) private var dismiss

    /// Opens on `initialStep` (the welcome page in the app; tests open any page).
    init(initialStep: OnboardingStep = .welcome) {
        let model = OnboardingViewModel()
        model.currentStep = initialStep
        _viewModel = StateObject(wrappedValue: model)
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                // Header
                headerView

                // Content: the page as laid out when it fits between the pinned header and footer,
                // otherwise the same page scrolling (BUG-2: a tall page cut the icon and the buttons).
                ViewThatFits(in: .vertical) {
                    contentView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    ScrollView(.vertical) {
                        contentView
                            .padding(.vertical, 12)
                    }
                }

                // Footer
                footerView
            }

            // Copied toast
            if viewModel.showCopiedToast {
                VStack {
                    Spacer()
                    copiedToast
                        .padding(.bottom, 100)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 700)
        .frame(minHeight: 360, idealHeight: 550, maxHeight: 550)
        .recordsMapOverlayFrame("onboarding.sheet")
    }

    private var headerView: some View {
        VStack(spacing: 8) {
            Image(systemName: viewModel.currentStep.icon)
                .font(.system(size: 48))
                .foregroundColor(.blue)
                .recordsMapOverlayFrame("onboarding.headerIcon")
                .accessibilityHidden(true)
                .padding(.top, 30)

            Text(viewModel.currentStep.title)
                .font(.largeTitle)
                .fontWeight(.bold)
                .accessibilityAddTraits(.isHeader)

            // Progress indicator
            HStack(spacing: 8) {
                ForEach(OnboardingStep.allCases, id: \.rawValue) { step in
                    Circle()
                        .fill(step.rawValue <= viewModel.currentStep.rawValue ? Color.blue : Color.gray.opacity(0.3))
                        .frame(width: 8, height: 8)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.Accessibility.onboardingProgress(step: viewModel.currentStep.rawValue + 1,
                                                                      of: OnboardingStep.allCases.count))
            .padding(.top, 8)
        }
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity)
        .background(Color(NSColor.windowBackgroundColor))
    }

    @ViewBuilder
    private var contentView: some View {
        switch viewModel.currentStep {
        case .welcome:
            welcomeStepView
        case .dependencies:
            dependenciesStepView
        case .deviceSetup:
            deviceSetupStepView
        case .complete:
            completeStepView
        }
    }

    private var footerView: some View {
        HStack {
            if viewModel.currentStep != .welcome {
                Button(L10n.text("onboarding.back", "Back")) {
                    viewModel.previousStep()
                }
                .keyboardShortcut(.cancelAction)
                .recordsMapOverlayFrame("onboarding.back")
            }

            Spacer()

            if viewModel.currentStep == .complete {
                Button(L10n.text("onboarding.getStarted", "Get Started")) {
                    viewModel.completeOnboarding()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .recordsMapOverlayFrame("onboarding.primary")
            } else {
                if viewModel.currentStep == .dependencies {
                    Button(viewModel.dependenciesPrimaryButtonTitle) {
                        viewModel.nextStep()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.isCheckingDependencies)
                    .recordsMapOverlayFrame("onboarding.primary")
                } else {
                    Button(L10n.text("onboarding.next", "Next")) {
                        viewModel.nextStep()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(viewModel.currentStep == .dependencies && viewModel.isCheckingDependencies)
                    .recordsMapOverlayFrame("onboarding.primary")
                }
            }
        }
        .padding()
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - Step Views

    private var welcomeStepView: some View {
        VStack(spacing: 20) {
            Spacer()

            Text(L10n.text("onboarding.welcome.tagline", "Capability-Based iOS Location Simulation"))
                .font(.title2)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                FeatureRow(
                    icon: "location.fill",
                    title: L10n.text("onboarding.feature.gps.title", "GPS Simulation"),
                    description: L10n.text("onboarding.feature.gps.description", "Set custom locations on your iOS device")
                )
                FeatureRow(
                    icon: "arrow.triangle.2.circlepath",
                    title: L10n.text("onboarding.feature.route.title", "Route Playback"),
                    description: L10n.text("onboarding.feature.route.description", "Follow GPX routes with realistic movement")
                )
                FeatureRow(
                    icon: "wifi",
                    title: L10n.text("onboarding.feature.transport.title", "USB & WiFi"),
                    description: L10n.text("onboarding.feature.transport.description", "Connect via USB or wireless tunnel")
                )
                FeatureRow(
                    icon: "lock.shield.fill",
                    title: L10n.text("onboarding.feature.secure.title", "Secure"),
                    description: L10n.text("onboarding.feature.secure.description", "All processing happens locally on your Mac")
                )
            }
            .padding(.vertical)

            Spacer()
        }
        .padding(.horizontal, 40)
    }

    private var dependenciesStepView: some View {
        VStack(spacing: 20) {
            if viewModel.isCheckingDependencies {
                Spacer()
                ProgressView(L10n.text("onboarding.dependencies.checking", "Checking system dependencies..."))
                    .scaleEffect(1.2)
                Spacer()
            } else if let result = viewModel.dependencyResult {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if result.allDependenciesMet {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(Organic.statusGreen)
                                    .font(.title2)
                                    .accessibilityHidden(true)
                                Text(L10n.text("onboarding.dependencies.allInstalled", "All dependencies are installed!"))
                                    .font(.headline)
                            }
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.green.opacity(0.1))
                            .cornerRadius(8)
                        } else {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(Organic.statusOrange)
                                    .font(.title2)
                                    .accessibilityHidden(true)
                                Text(L10n.text("onboarding.dependencies.someMissing", "Some dependencies are missing"))
                                    .font(.headline)
                            }
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.1))
                            .cornerRadius(8)
                        }

                        // Python 3
                        DependencyCard(
                            title: L10n.Onboarding.pythonTitle(ManagedLocationRuntimeContract.pythonSnapshotVersion),
                            installed: result.python3Installed,
                            valid: result.pythonVersionValid,
                            version: result.pythonVersion,
                            installCommand: L10n.Onboarding.pythonDetail(ManagedLocationRuntimeContract.pythonSnapshotVersion),
                            onInstall: nil
                        )

                        // pymobiledevice3
                        DependencyCard(
                            title: "pymobiledevice3",
                            installed: result.pymobiledevice3Installed,
                            valid: result.pymobiledevice3VersionValid,
                            version: result.pymobiledevice3Version,
                            capabilitiesMissing: result.pymobiledevice3CapabilitiesMissing,
                            installCommand: nil,
                            onInstall: {
                                Task {
                                    await DependencyValidator.shared.installLatestPymobiledevice3()
                                    await viewModel.checkDependencies()
                                }
                            }
                        )

                        Button(L10n.text("onboarding.dependencies.recheck", "Re-check Dependencies")) {
                            Task { await viewModel.checkDependencies() }
                        }
                        .padding(.top)
                    }
                    .padding()
                }
            } else {
                Spacer()
                Text(L10n.text("onboarding.dependencies.clickNext", "Click Next to check dependencies"))
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
    }

    private var deviceSetupStepView: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L10n.text("onboarding.deviceSetup.heading", "Prepare Your iOS Device"))
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 16) {
                SetupStep(
                    number: 1,
                    title: L10n.text("onboarding.step2.title", "Enable Developer Mode"),
                    description: L10n.text("onboarding.deviceSetup.developerMode.description", "Settings → Privacy & Security → Developer Mode → ON")
                )
                SetupStep(
                    number: 2,
                    title: L10n.text("onboarding.deviceSetup.trust.title", "Trust This Computer"),
                    description: L10n.text("onboarding.deviceSetup.trust.description", "Connect via USB and tap 'Trust' when prompted")
                )
                SetupStep(
                    number: 3,
                    title: L10n.text("onboarding.step1.title", "Connect Device"),
                    description: L10n.text("onboarding.deviceSetup.connect.description", "Use USB for fastest connection, or WiFi for convenience")
                )
            }

            Spacer()

            HStack {
                Image(systemName: "info.circle")
                    .foregroundColor(.blue)
                    .accessibilityHidden(true)
                Text(L10n.text("onboarding.deviceSetup.note", "Developer Mode requires an Apple ID and device restart"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.blue.opacity(0.1))
            .cornerRadius(8)
        }
        .padding(.horizontal, 40)
    }

    private var completeStepView: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 80))
                .foregroundColor(Organic.statusGreen)
                .accessibilityHidden(true)

            Text(L10n.text("onboarding.complete.heading", "You're All Set!"))
                .font(.title)
                .fontWeight(.bold)

            Text(L10n.text("onboarding.complete.subtitle", "PathChanger is ready to use"))
                .foregroundColor(.secondary)

            Spacer()

            VStack(alignment: .leading, spacing: 12) {
                QuickTip(icon: "location.circle.fill", text: L10n.text("onboarding.complete.tip1", "Connect your device and start the tunnel"))
                QuickTip(icon: "map.fill", text: L10n.text("onboarding.complete.tip2", "Click the map to set a location"))
                QuickTip(icon: "arrow.triangle.2.circlepath", text: L10n.text("onboarding.complete.tip3", "Import GPX files for route playback"))
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(12)

            Spacer()
        }
        .padding(.horizontal, 40)
    }

    private var copiedToast: some View {
        HStack {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(Organic.statusGreen)
                .accessibilityHidden(true)
            Text(L10n.text("onboarding.copied", "Copied to clipboard"))
                .fontWeight(.medium)
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
        .shadow(radius: 4)
    }
}

// MARK: - Supporting Views

struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.blue)
                .frame(width: 30)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .fontWeight(.semibold)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct DependencyCard: View {
    let title: String
    let installed: Bool
    let valid: Bool
    let version: String?
    var capabilitiesMissing: Bool = false
    let installCommand: String?
    let onInstall: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: installed && valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(installed && valid ? Organic.statusGreen : Organic.statusRed)
                    .accessibilityHidden(true)

                Text(title)
                    .fontWeight(.semibold)

                Spacer()

                if let version = version {
                    Text(version)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            // UI-008: the card's name, version and state read as one element.
            .accessibilityElement(children: .combine)
            .accessibilityValue(statusText)

            if !installed || !valid {
                VStack(alignment: .leading, spacing: 8) {
                    Text(statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    if let onInstall {
                        Button(L10n.text("onboarding.dependency.installButton", "Install in PathChanger")) {
                            onInstall()
                        }
                        .buttonStyle(.borderedProminent)
                    } else if let installCommand {
                        Text(installCommand)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(8)
    }

    var statusText: String {
        if installed && valid {
            return NSLocalizedString("onboarding.dependency.installed", comment: "Dependency state")
        }
        if installed && capabilitiesMissing {
            return NSLocalizedString("onboarding.dependency.capabilitiesMissing", comment: "Dependency state")
        }
        return installed
            ? NSLocalizedString("onboarding.dependency.versionTooOld", comment: "Dependency state")
            : NSLocalizedString("onboarding.dependency.notInstalled", comment: "Dependency state")
    }
}

struct SetupStep: View {
    let number: Int
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                Circle()
                    .fill(Organic.actionBlue)
                    .frame(width: 32, height: 32)
                Text("\(number)")
                    .foregroundColor(.white)
                    .fontWeight(.bold)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .fontWeight(.semibold)
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct QuickTip: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.blue)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
        }
    }
}

// MARK: - Preview

struct OnboardingView_Previews: PreviewProvider {
    static var previews: some View {
        OnboardingView()
    }
}
