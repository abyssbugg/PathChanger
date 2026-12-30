//
//  OrganicSlider.swift
//  PathChanger
//
//  Auto + range control from the pth mock.
//

import SwiftUI
import AppKit
import MapKit

struct OrganicSliderRow: View {
    let title: String
    let valueLabel: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double
    var isAuto: Bool = false
    /// Nil hides the Auto toggle; the slider is then always manual.
    var onToggleAuto: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(Organic.body(12, weight: .semibold))
                .foregroundStyle(Organic.neutral700)
                .frame(width: 72, alignment: .leading)

            if let onToggleAuto {
                Button(action: onToggleAuto) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(isAuto ? Organic.sage800 : Organic.neutral600)
                        .frame(width: 26, height: 22)
                        .background(isAuto ? Organic.sage100 : Color.clear)
                        .overlay(
                            Capsule(style: .circular).stroke(isAuto ? Organic.sage600 : Organic.neutral400, lineWidth: 1)
                        )
                        .clipShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .help(isAuto ? "Auto — follow travel mode" : "Manual")
                .accessibilityLabel("Automatic speed")
                .accessibilityValue(isAuto ? "On, follows the travel mode" : "Off")
            }

            // Step-less, so no tick line (D-UX2); the binding snaps to `step`.
            Slider(value: Binding(get: { value }, set: { value = Self.snapped($0, step: step, in: range) }), in: range)
                .accessibilityLabel(title)
                .accessibilityValue(valueLabel)
                .disabled(sliderIsAuto)
                .opacity(sliderIsAuto ? 0.55 : 1)
                .tint(Organic.accent600)
                .controlSize(.small)

            Text(valueLabel)
                .font(Organic.mono(11.5))
                .foregroundStyle(Organic.neutral700)
                .frame(width: 62, alignment: .trailing)
        }
    }

    private var sliderIsAuto: Bool { isAuto && onToggleAuto != nil }

    /// `value` on the nearest `step` from the range's start, inside the range (a step-less
    /// slider snaps through this, so no tick line is drawn).
    static func snapped(_ value: Double, step: Double, in range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        let steps = ((value - range.lowerBound) / step).rounded()
        return min(max(range.lowerBound + steps * step, range.lowerBound), range.upperBound)
    }
}

// MARK: - Panel scroll view with always-visible scroll bars (UI-002/UI-003)

/// The scroll region of a panel that can overflow (mode cards, Saved card, Settings panel).
/// Keeps a classic always-visible scroller whenever content overflows and reserves its actual
/// width in SwiftUI layout so right-edge controls never clip behind the legacy scrollbar track.
/// Non-overflowing cards (Teleport, Joystick) auto-hide the scroller and keep symmetric gutters.
struct PersistentScrollView<Content: View>: View {
    private let content: Content
    @State private var trailingScrollerInset: CGFloat = 0

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content
                .padding(.trailing, trailingScrollerInset)
                .background(
                    PersistentScrollBarsAnchor { inset in
                        if abs(trailingScrollerInset - inset) > 0.5 {
                            trailingScrollerInset = inset
                        }
                    }
                )
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.visible)
    }
}

private struct PersistentScrollBarsAnchor: NSViewRepresentable {
    let onScrollerInsetChange: @MainActor (CGFloat) -> Void

    func makeNSView(context: Context) -> AnchorView { AnchorView(onScrollerInsetChange: onScrollerInsetChange) }
    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.onScrollerInsetChange = onScrollerInsetChange
        nsView.apply()
    }

    final class AnchorView: NSView {
        var onScrollerInsetChange: @MainActor (CGFloat) -> Void
        private var styleObserver: NSObjectProtocol?
        private var clipFrameObserver: NSObjectProtocol?
        private var lastInset: CGFloat = 0
        private var isApplying = false

        init(onScrollerInsetChange: @escaping @MainActor (CGFloat) -> Void) {
            self.onScrollerInsetChange = onScrollerInsetChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard window != nil else { return }
            if styleObserver == nil {
                styleObserver = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            }
            if clipFrameObserver == nil, let clip = enclosingScrollView?.contentView {
                clip.postsFrameChangedNotifications = true
                clipFrameObserver = NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: clip, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard !isApplying, let scroll = enclosingScrollView else { return }
            isApplying = true
            defer { isApplying = false }
            let visibleHeight = scroll.contentView.bounds.height
            let documentHeight = scroll.documentView?.frame.height ?? 0
            guard visibleHeight > 1 else { return }
            let overflows = documentHeight > visibleHeight + 1
            var styleChanged = false
            if overflows {
                if scroll.scrollerStyle != .legacy {
                    scroll.scrollerStyle = .legacy
                    styleChanged = true
                }
                if scroll.autohidesScrollers {
                    scroll.autohidesScrollers = false
                    styleChanged = true
                }
            } else {
                let preferred = NSScroller.preferredScrollerStyle
                if scroll.scrollerStyle != preferred {
                    scroll.scrollerStyle = preferred
                    styleChanged = true
                }
                if !scroll.autohidesScrollers {
                    scroll.autohidesScrollers = true
                    styleChanged = true
                }
            }
            if styleChanged { scroll.tile() }
            let visibleWidth = scroll.contentView.bounds.width
            // Measure against `bounds.width` (SwiftUI's actual laid-out child width) rather than
            // `scroll.bounds.width`, so system `.legacy` scrollers where SwiftUI already shrinks
            // the child never double-inset, while sub-point overflows still reserve the true overlap.
            let neededInset: CGFloat = (bounds.width > 1 && visibleWidth > 1)
                ? max(0, ceil(bounds.width - visibleWidth))
                : 0
            if abs(lastInset - neededInset) > 0.5 {
                lastInset = neededInset
                let report = onScrollerInsetChange
                DispatchQueue.main.async { report(neededInset) }
            }
        }

        deinit {
            if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) }
            if let clipFrameObserver { NotificationCenter.default.removeObserver(clipFrameObserver) }
        }
    }
}

/// Builds Apple's unified Maps Look Around URL (`https://maps.apple.com/look-around?coordinate=<lat>,<lon>`),
/// which opens directly into interactive 360° street-level Look Around in Apple Maps on macOS 15.4+
/// (and Apple Maps on the web on earlier macOS versions; Apple's embedded macOS
/// `MKLookAroundViewController` disables inline pan/walk gestures).
enum LookAroundExternalURL {
    /// Formats a coordinate component to six ASCII decimal places using integer microdegrees so
    /// output never depends on the process locale's decimal separator or negative-zero sign.
    private static func formatCoordinate(_ value: Double) -> String {
        let normalized = value == 0 ? 0 : value
        let scaled = Int64((normalized * 1_000_000).rounded())
        let sign = scaled < 0 ? "-" : ""
        let absScaled = scaled.magnitude
        let whole = absScaled / 1_000_000
        let frac = String(absScaled % 1_000_000)
        let padded = String(repeating: "0", count: max(0, 6 - frac.count)) + frac
        return "\(sign)\(whole).\(padded)"
    }

    static func appleMapsURL(for coordinate: LocationCoordinate) -> URL? {
        guard coordinate.isValid else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/look-around"
        components.queryItems = [
            URLQueryItem(
                name: "coordinate",
                value: "\(formatCoordinate(coordinate.latitude)),\(formatCoordinate(coordinate.longitude))"
            )
        ]
        return components.url
    }

    @discardableResult
    static func openInAppleMaps(
        _ coordinate: LocationCoordinate,
        opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Bool {
        guard let url = appleMapsURL(for: coordinate) else { return false }
        return opener(url)
    }
}

extension LookAroundController {
    @discardableResult
    func openInAppleMaps(
        _ coordinate: LocationCoordinate,
        opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Bool {
        if LookAroundExternalURL.openInAppleMaps(coordinate, opener: opener) {
            openInMapsError = nil
            return true
        }
        openInMapsError = L10n.text("map.lookAround.openInMapsFailed", "Couldn't open Apple Maps.")
        return false
    }
}

struct LookAroundOpenErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Organic.danger)
                .accessibilityHidden(true)
            Text(message)
                .font(Organic.body(11.5, weight: .medium))
                .foregroundStyle(Organic.neutral800)
                .lineLimit(2)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Organic.neutral700)
                    .frame(width: 18, height: 18)
                    .background(Organic.neutral200)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.Action.close)
            .accessibilityLabel(L10n.Action.close)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Organic.neutral100.opacity(0.95))
        .clipShape(Capsule(style: .circular))
        .overlay(Capsule(style: .circular).stroke(Organic.neutral300, lineWidth: 1))
        .shadow(color: Organic.shadow.opacity(0.16), radius: 6, y: 2)
        .accessibilityIdentifier("map.lookAround.openInMapsError")
    }
}

/// Edge-to-edge macOS street-level Look Around preview wrapping `MKLookAroundViewController`
/// (unlike SwiftUI `LookAroundPreview`, which letterboxes into a center square on macOS).
/// Note: Apple's macOS MapKit disables inline 360° pan and street-walk gestures inside embedded
/// `MKLookAroundViewController` instances; full 360° exploration opens in Apple Maps via
/// `LookAroundExternalURL`.
struct InteractiveLookAroundView: NSViewControllerRepresentable {
    let scene: MKLookAroundScene

    /// `MKLookAroundViewController.scene` is a `copy` property in Objective-C, so comparing
    /// `nsViewController.scene !== scene` would always be true and reset camera orientation on
    /// every SwiftUI redraw. Retaining the last incoming scene reference here also prevents
    /// heap-address reuse (ABA) if a scene is swapped directly between `.available` states.
    final class Coordinator {
        private var appliedScene: AnyObject?

        func shouldApplyScene(_ scene: AnyObject) -> Bool {
            guard appliedScene !== scene else { return false }
            appliedScene = scene
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSViewController(context: Context) -> MKLookAroundViewController {
        let controller = MKLookAroundViewController(scene: scene)
        _ = context.coordinator.shouldApplyScene(scene)
        controller.isNavigationEnabled = true
        controller.showsRoadLabels = true
        controller.pointOfInterestFilter = .includingAll
        controller.badgePosition = .bottomTrailing
        controller.view.autoresizingMask = [.width, .height]
        return controller
    }

    func updateNSViewController(_ nsViewController: MKLookAroundViewController, context: Context) {
        if context.coordinator.shouldApplyScene(scene) {
            nsViewController.scene = scene
        }
    }
}

/// Observes `.leftMouseDown` inside its bounds (and optionally the matching `.leftMouseUp`
/// anywhere in the app, even after dragging off) while returning every event untouched so
/// native `NSTextField` editing and SwiftUI `Button` actions are unaffected.
/// - Fixes fresh-launch clicks where `NSApp.currentEvent` rolls over before SwiftUI runs `.onChange`.
/// - Lets Search suppress premature blur-collapse between `mouseDown` and `mouseUp` on `→`, `×`,
///   result rows, and the `[🔍]` toggle, while respecting `isEnabled` behind same-window modals.
struct SearchClickMonitor: NSViewRepresentable {
    var isEnabled = true
    let onMouseDown: @MainActor () -> Void
    var onMouseUpAfterDown: (@MainActor () -> Void)?

    func makeNSView(context: Context) -> MonitorView {
        MonitorView(isEnabled: isEnabled, onMouseDown: onMouseDown, onMouseUpAfterDown: onMouseUpAfterDown)
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onMouseDown = onMouseDown
        nsView.onMouseUpAfterDown = onMouseUpAfterDown
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.uninstall()
    }

    final class MonitorView: NSView {
        var isEnabled: Bool
        var onMouseDown: @MainActor () -> Void
        var onMouseUpAfterDown: (@MainActor () -> Void)?
        private nonisolated(unsafe) var monitor: Any?
        private nonisolated(unsafe) var resignObserver: NSObjectProtocol?
        private var isTrackingDown = false

        init(
            isEnabled: Bool,
            onMouseDown: @escaping @MainActor () -> Void,
            onMouseUpAfterDown: (@MainActor () -> Void)?
        ) {
            self.isEnabled = isEnabled
            self.onMouseDown = onMouseDown
            self.onMouseUpAfterDown = onMouseUpAfterDown
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { installIfNeeded() } else { uninstall() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { uninstall() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func installIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                MainActor.assumeIsolated { self.handle(event) }
                return event
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishTrackingIfNeeded() }
            }
        }

        @MainActor
        private func handle(_ event: NSEvent) {
            if event.type == .leftMouseUp {
                finishTrackingIfNeeded()
                return
            }
            guard isEnabled, let win = window, event.window === win, !isHiddenOrHasHiddenAncestor else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            onMouseDown()
            if onMouseUpAfterDown != nil { isTrackingDown = true }
        }

        @MainActor
        private func finishTrackingIfNeeded() {
            guard isTrackingDown else { return }
            isTrackingDown = false
            let callback = onMouseUpAfterDown
            DispatchQueue.main.async { callback?() }
        }

        func uninstall() {
            finishTrackingIfNeeded()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
                self.resignObserver = nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        }
    }
}
