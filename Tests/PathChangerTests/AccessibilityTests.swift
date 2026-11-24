//
//  AccessibilityTests.swift
//  PathChangerTests
//
//  F-26: tests for accessibility behavior that is actually mounted. The identifier,
//  label, hint, focus-manager, keyboard-shortcut and contrast-ratio tables described a
//  UI that does not exist and had zero production call sites; they were removed rather
//  than kept as passing-but-meaningless stubs. What remains tests real types and the
//  VoiceOver announcer's actual delivery.
//

import XCTest
@testable import PathChanger

// MARK: - Toast accessibility (real ToastType)

final class ToastAccessibilityTests: XCTestCase {

    func testToastTypesHaveIcons() {
        XCTAssertFalse(ToastType.success.icon.isEmpty)
        XCTAssertFalse(ToastType.error.icon.isEmpty)
        XCTAssertFalse(ToastType.warning.icon.isEmpty)
        XCTAssertFalse(ToastType.info.icon.isEmpty)
    }

    func testToastTypesHaveDistinctColors() {
        XCTAssertNotEqual(String(describing: ToastType.success.color), String(describing: ToastType.error.color))
        XCTAssertNotEqual(String(describing: ToastType.warning.color), String(describing: ToastType.info.color))
    }
}

// MARK: - Onboarding accessibility (real OnboardingStep)

final class OnboardingAccessibilityTests: XCTestCase {

    func testOnboardingStepTitlesAreDescriptive() {
        for step in OnboardingStep.allCases {
            XCTAssertFalse(step.title.isEmpty, "Step \(step) should have a title")
            XCTAssertGreaterThan(step.title.count, 5, "Step title should be descriptive")
        }
    }

    func testOnboardingStepsHaveIcons() {
        for step in OnboardingStep.allCases {
            XCTAssertFalse(step.icon.isEmpty, "Step \(step) should have an icon")
        }
    }
}

// MARK: - Simulation speed accessibility (real SimulationSpeed)

final class SimulationTypeAccessibilityTests: XCTestCase {

    func testSimulationSpeedsHaveDisplayNames() {
        for speed in SimulationSpeed.allCases {
            XCTAssertFalse(speed.displayName.isEmpty, "Speed \(speed) should have display name")
        }
    }

    func testSimulationSpeedsHaveIcons() {
        for speed in SimulationSpeed.allCases {
            XCTAssertFalse(speed.icon.isEmpty, "Speed \(speed) should have icon")
        }
    }
}

// MARK: - Announcer delivery (lane L-ui, F-26)

/// `announce` used to post a notification with no user info, so the message was dropped
/// and VoiceOver heard nothing. The payload — message and priority — must actually be
/// posted, through an injectable seam so tests never touch AppKit.
@MainActor
final class AccessibilityAnnouncerDeliveryTests: XCTestCase {

    private func capturePosts(
        _ announcer: AccessibilityAnnouncer,
        _ body: (AccessibilityAnnouncer) -> Void
    ) -> [(element: Any, userInfo: [NSAccessibility.NotificationUserInfoKey: Any])] {
        var posted: [(Any, [NSAccessibility.NotificationUserInfoKey: Any])] = []
        let previous = announcer.postAnnouncement
        announcer.postAnnouncement = { element, userInfo in posted.append((element, userInfo)) }
        defer { announcer.postAnnouncement = previous }
        body(announcer)
        return posted
    }

    func testAnnouncePostsTheMessageItself() {
        let announcer = AccessibilityAnnouncer.shared
        let posted = capturePosts(announcer) { $0.announce("Route imported") }
        XCTAssertEqual(posted.count, 1, "one announcement per call")
        XCTAssertEqual(posted.first?.userInfo[.announcement] as? String, "Route imported",
                       "the spoken text is the message, not an empty notification")
    }

    func testAnnounceMapsPriorityOntoTheAnnouncementLevel() {
        let announcer = AccessibilityAnnouncer.shared
        let normal = capturePosts(announcer) { $0.announce("Simulation paused") }
        let high = capturePosts(announcer) { $0.announce("Tunnel lost", priority: .high) }
        let normalLevel = normal.first?.userInfo[.priority] as? Int
        let highLevel = high.first?.userInfo[.priority] as? Int
        XCTAssertNotNil(normalLevel)
        XCTAssertNotNil(highLevel)
        XCTAssertGreaterThan(highLevel ?? 0, normalLevel ?? 0,
                             "high priority interrupts; normal waits for the current speech")
    }

    func testConvenienceAnnouncementsCarryTheirText() {
        let announcer = AccessibilityAnnouncer.shared
        let posted = capturePosts(announcer) {
            $0.announceError("Tunnel refused")
            $0.announceLocationSet(latitude: 35.5, longitude: 139.5)
        }
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[0].userInfo[.announcement] as? String, "Error: Tunnel refused")
        XCTAssertFalse((posted[1].userInfo[.announcement] as? String ?? "").isEmpty)
    }
}
