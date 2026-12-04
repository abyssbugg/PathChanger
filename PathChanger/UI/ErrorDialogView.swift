//
//  ErrorDialogView.swift
//  PathChanger
//
//  User-friendly error dialogs with actionable guidance
//

import SwiftUI

// MARK: - Error Dialog View


// MARK: - Enhanced Error Dialog with Recovery Actions

struct EnhancedErrorDialogView: View {
    let error: ErrorHandler.AppError
    let onDismiss: () -> Void
    let onAction: ((ErrorHandler.ErrorAction) -> Void)?
    let onLearnMore: ((URL) -> Void)?

    var body: some View {
        VStack(spacing: 16) {
            // Icon with animation
            Image(systemName: iconForType(error.type))
                .font(.system(size: 48))
                .foregroundColor(colorForType(error.type))
                .symbolEffect(.pulse, isActive: error.type == .connection)

            // Title
            Text(titleForType(error.type))
                .font(.headline)

            // Message
            Text(error.message)
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            // Suggestion with recovery steps
            if let suggestion = error.suggestion {
                VStack(alignment: .leading, spacing: 8) {
                    Label("How to fix:", systemImage: "lightbulb.fill")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(Organic.statusOrange)

                    Text(suggestion)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1))
                .cornerRadius(8)
            }

            // Actions with Learn More
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Button("Dismiss") {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)

                    if let action = error.action, let onAction = onAction {
                        Button(actionButtonTitle(action)) {
                            onAction(action)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                // Learn More link
                Button(action: {
                    if let url = helpURLForType(error.type) {
                        onLearnMore?(url)
                    }
                }) {
                    Label("Learn More", systemImage: "questionmark.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundColor(Organic.statusBlue)
            }
        }
        .padding(24)
        .frame(maxWidth: 400)
    }

    private func iconForType(_ type: ErrorHandler.ErrorType) -> String {
        switch type {
        case .connection: return "wifi.exclamationmark"
        case .device: return "iphone.slash"
        case .location: return "location.slash"
        case .permission: return "lock.shield"
        case .network: return "network.slash"
        case .system: return "exclamationmark.triangle"
        case .iosVersionUnsupported: return "exclamationmark.triangle.fill"
        }
    }

    private func colorForType(_ type: ErrorHandler.ErrorType) -> Color {
        switch type {
        case .connection, .network: return Organic.statusOrange
        case .device: return Organic.statusRed
        case .location: return Organic.statusBlue
        case .permission: return .purple
        case .system: return .gray
        case .iosVersionUnsupported: return Organic.statusOrange
        }
    }

    private func titleForType(_ type: ErrorHandler.ErrorType) -> String {
        switch type {
        case .connection: return "Connection Error"
        case .device: return "Device Error"
        case .location: return "Location Error"
        case .permission: return "Permission Required"
        case .network: return "Network Error"
        case .system: return "Error"
        case .iosVersionUnsupported: return "Keep the tunnel running"
        }
    }

    private func actionButtonTitle(_ action: ErrorHandler.ErrorAction) -> String {
        switch action {
        case .retry: return "Retry"
        case .openSettings: return "Open Settings"
        case .startTunneld: return "Start Tunnel"
        case .enableDeveloperMode: return "Enable Developer Mode"
        case .checkConnection: return "Check Connection"
        }
    }

    private func helpURLForType(_ type: ErrorHandler.ErrorType) -> URL? {
        // Help lives in this repository's docs and issue tracker, not a stale org or
        // the upstream dependency's tracker (F-15.5).
        switch type {
        case .iosVersionUnsupported:
            return URL(string: "https://github.com/abyssbugg/PathChanger/issues")
        default:
            return URL(string: "https://github.com/abyssbugg/PathChanger")
        }
    }
}

// MARK: - iOS 18+ Warning Dialog

struct IOS18WarningDialogView: View {
    let deviceVersion: String
    let onDismiss: () -> Void
    let onLearnMore: ((URL) -> Void)?

    var body: some View {
        VStack(spacing: 16) {
            // Warning icon
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundColor(Organic.statusOrange)
                .symbolEffect(.pulse)

            // Title
            Text("iOS \(deviceVersion) — keep the tunnel running")
                .font(.headline)

            // Message
            Text("PathChanger will attempt location injection on this iOS version. If the pin snaps back, restart the tunnel and leave the app open.")
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            // Downgrade instructions
            VStack(alignment: .leading, spacing: 8) {
                Label("If spoofing fails:", systemImage: "lightbulb.fill")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(Organic.statusOrange)

                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Start Tunnel from PathChanger")
                    Text("2. Use USB or the same Wi-Fi as this Mac")
                    Text("3. Leave PathChanger open while the spoof is active")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.1))
            .cornerRadius(8)

            // Actions
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Button("Dismiss") {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)

                    Button("Learn More") {
                        if let url = URL(string: "https://github.com/abyssbugg/PathChanger") {
                            onLearnMore?(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }

            }
        }
        .padding(24)
        .frame(maxWidth: 400)
    }
}

// MARK: - Developer Mode Guide Sheet



#if DEBUG
#endif
