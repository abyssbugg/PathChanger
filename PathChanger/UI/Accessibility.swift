//
//  Accessibility.swift
//  PathChanger
//
//  VoiceOver announcements for state changes the GUI reports (F-26). The identifier,
//  label, hint, focus-manager, keyboard-shortcut, contrast-ratio and grouped-element
//  tables that used to live here described a UI that does not exist and had zero
//  production call sites; they were removed rather than kept as passing-but-meaningless
//  stubs. Mounted views use `.accessibilityLabel`/`.accessibilityElement` directly.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Accessibility Announcements

@MainActor
class AccessibilityAnnouncer {
    static let shared = AccessibilityAnnouncer()

    /// Posts the announcement notification; injectable so tests observe the real payload
    /// (message + priority) without touching AppKit state.
    var postAnnouncement: (Any, [NSAccessibility.NotificationUserInfoKey: Any]) -> Void = { element, userInfo in
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: userInfo)
    }

    private init() {}

    /// Announces a message to VoiceOver users. The text itself is carried in the
    /// notification's user info — posting an empty notification announces nothing.
    func announce(_ message: String, priority: AnnouncementPriority = .normal) {
        #if os(macOS)
        // NSAccessibilityPriorityLevel: low 10, medium 50, high 90. A high-priority
        // announcement interrupts current speech; normal waits its turn.
        let level = priority == .high ? 90 : 50
        let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
            .announcement: message,
            .priority: level
        ]
        postAnnouncement(NSApp, userInfo)
        #endif
    }

    enum AnnouncementPriority {
        case normal
        case high
    }

    // MARK: - Common Announcements

    func announceDeviceConnected(_ deviceName: String) {
        announce("\(deviceName) connected", priority: .high)
    }

    func announceDeviceDisconnected(_ deviceName: String) {
        announce("\(deviceName) disconnected", priority: .high)
    }

    func announceSimulationStarted(_ mode: String) {
        announce("Simulation started in \(mode) mode")
    }

    func announceSimulationPaused() {
        announce("Simulation paused")
    }

    func announceSimulationStopped() {
        announce("Simulation stopped")
    }

    func announceLocationSet(latitude: Double, longitude: Double) {
        announce(String(format: "Location set to %.4f, %.4f", latitude, longitude))
    }

    func announceError(_ message: String) {
        announce("Error: \(message)", priority: .high)
    }
}

/// Pure accessibility/tooltip copy for the map-panel toggle handle (BL-044 / PR #22 review).
/// When Saved & History is open, tapping switches to the mode card rather than hiding it,
/// so "Hide panel" is reserved strictly for `cardOpen && !savedOpen`.
enum PanelHandlePresentation {
    static func label(cardOpen: Bool, savedOpen: Bool, modeTitle: String) -> String {
        cardOpen && !savedOpen ? L10n.Accessibility.hidePanel : L10n.Accessibility.showPanel(modeTitle)
    }
}
