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

// MARK: - Hybrid Stop-Mode Card Components

/// Sleek macOS-style segmented capsule control for route behavior options (`Travel | Jump`,
/// `Fixed | Realistic`, `Automatically | One stop per Move`, `One way | Loop | Back and forth`).
/// Uses an inline label + pill row when `inline` is true (compact binary choices) and a full-width
/// track under a compact label otherwise.
struct OrganicSegmentedControl<Option: Hashable>: View {
    let label: String
    let identifier: String
    @Binding var selection: Option
    let options: [Option]
    let title: (Option) -> String
    var inline: Bool = false

    var body: some View {
        Group {
            if inline {
                HStack(spacing: 8) {
                    Text(label)
                        .font(Organic.body(11.5, weight: .semibold))
                        .foregroundStyle(Organic.neutral700)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                    Spacer(minLength: 4)
                    track
                        .frame(width: 164)
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text(label)
                        .font(Organic.body(11.5, weight: .semibold))
                        .foregroundStyle(Organic.neutral700)
                        .accessibilityHidden(true)
                    track
                }
            }
        }
    }

    private var track: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = selection == option
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(Organic.body(11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Organic.accent800 : Organic.neutral700)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .padding(.horizontal, 6)
                        .background(
                            Capsule(style: .circular)
                                .fill(selected ? Organic.accent100 : Color.clear)
                        )
                        .overlay(
                            Capsule(style: .circular)
                                .strokeBorder(selected ? Organic.accent400 : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Capsule(style: .circular))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title(option))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule(style: .circular).fill(Organic.bg))
        .overlay(Capsule(style: .circular).strokeBorder(Organic.neutral300, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

/// Compact single-line telemetry bar for straight-line distance, ETA, or current Jump stop.
struct StopMetricsStrip: View {
    struct Item {
        let system: String
        let title: String
        let value: String
        var accessibilityTitle: String?
        var tooltip: String?
    }

    let items: [Item]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Rectangle().fill(Organic.neutral300).frame(width: 1, height: 18).accessibilityHidden(true)
                }
                HStack(spacing: 4) {
                    Image(systemName: item.system)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Organic.neutral700)
                        .accessibilityHidden(true)
                    Text(item.title)
                        .font(Organic.body(10, weight: .medium))
                        .foregroundStyle(Organic.neutral700)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    Text(item.value)
                        .font(Organic.mono(11.5, weight: .bold))
                        .foregroundStyle(Organic.neutral900)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .layoutPriority(1)
                }
                .padding(.horizontal, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.tooltip ?? "")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.accessibilityTitle ?? item.title): \(item.value)")
            }
        }
        .padding(.vertical, 7)
        .background(Organic.bg.opacity(0.55))
    }
}

/// Compact live telemetry body for `StopRunPanel`: single-row status + stop badge + tabular
/// countdown, 4pt progress bar, 1-line truth summary with clickable `ⓘ` details popover, and
/// optional 1-line route detour/fallback chip.
struct StopRunTelemetryContent: View {
    let progress: StopProgress
    let iconName: String
    let summary: String?
    let explanation: String?
    @State private var showsDetails = false

    private var headerAccessibilityLabel: String {
        StopTravelCardText.headerAccessibilityLabel(progress)
    }

    var body: some View {
        let countdown = StopTravelCardText.countdown(progress)
        let fraction = StopTravelCardText.phaseFraction(progress)
        let stopBadge = StopTravelCardText.stopFractionLabel(progress)
        let routeAlert = StopTravelCardText.compactRouteAlert(progress)
        let hasDetails = (explanation != nil) || (routeAlert != nil)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 5) {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(progress.isPaused ? Organic.neutral700 : Organic.accent700)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(progress.isPaused ? Organic.neutral300 : Organic.accent200))
                    .accessibilityHidden(true)

                Text(StopTravelCardText.compactPhaseTitle(progress))
                    .font(Organic.body(12.5, weight: .bold))
                    .foregroundStyle(Organic.neutral900)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if let stopBadge {
                    Text(stopBadge)
                        .font(Organic.mono(10, weight: .bold))
                        .foregroundStyle(progress.isPaused ? Organic.neutral800 : Organic.accent800)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(progress.isPaused ? Organic.neutral300.opacity(0.75) : Organic.accent200.opacity(0.9)))
                        .monospacedDigit()
                        .layoutPriority(1)
                }

                Spacer(minLength: 2)

                if let countdown {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        if let caption = StopTravelCardText.countdownCaption(progress) {
                            Text(caption)
                                .font(Organic.body(9.5, weight: .semibold))
                                .foregroundStyle(Organic.neutral700)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        Text(StopTravelCardText.clock(countdown))
                            .font(Organic.mono(16, weight: .bold))
                            .foregroundStyle(progress.isPaused ? Organic.neutral700 : Organic.accent800)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .layoutPriority(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(headerAccessibilityLabel)
            .accessibilityValue(countdown.map { seconds in
                [StopTravelCardText.countdownCaption(progress), StopTravelCardText.clock(seconds)].compactMap { $0 }.joined(separator: " ")
            } ?? "")

            if let fraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(progress.isPaused ? Organic.neutral300 : Organic.accent200)
                        Capsule()
                            .fill(progress.isPaused ? Organic.neutral500 : Organic.accent600)
                            .frame(width: max(proxy.size.width * fraction, 4))
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
            }

            if summary != nil || hasDetails {
                HStack(alignment: .center, spacing: 6) {
                    if let summary {
                        Text(summary)
                            .font(Organic.body(11, weight: .medium))
                            .foregroundStyle(Organic.neutral700)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if let routeAlert {
                        routeAlertPill(routeAlert)
                    }
                    Spacer(minLength: 2)
                    if hasDetails {
                        Button {
                            showsDetails.toggle()
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Organic.neutral700)
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(detailsTooltip(explanation: explanation, routeAlert: routeAlert))
                        .accessibilityLabel(L10n.text("location.stops.details", "Run details"))
                        .accessibilityIdentifier("location.stops.details")
                        .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                            detailsPopoverBody(explanation: explanation, routeAlert: routeAlert)
                        }
                    }
                }
            }

            if summary != nil, let routeAlert {
                routeAlertPill(routeAlert)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Organic.radiusGroup, style: .continuous)
                .fill(progress.isPaused ? Organic.neutral200 : Organic.accent100)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Organic.radiusGroup, style: .continuous)
                .strokeBorder(progress.isPaused ? Organic.neutral400 : Organic.accent300, lineWidth: 1)
        )
        .onChange(of: hasDetails) { _, available in
            if !available { showsDetails = false }
        }
    }

    private func routeAlertPill(_ alert: StopTravelCardText.RouteAlert) -> some View {
        HStack(spacing: 5) {
            Image(systemName: alert.isFallback ? "line.diagonal" : "exclamationmark.triangle.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Organic.accent700)
                .accessibilityHidden(true)
            Text(alert.text)
                .font(Organic.body(10.5, weight: .medium))
                .foregroundStyle(alert.isFallback ? Organic.accent800 : Organic.neutral700)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .help(alert.detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(alert.detail)
    }

    private func detailsTooltip(explanation: String?, routeAlert: StopTravelCardText.RouteAlert?) -> String {
        [explanation, routeAlert?.detail].compactMap { $0 }.joined(separator: "\n")
    }

    private func detailsPopoverBody(explanation: String?, routeAlert: StopTravelCardText.RouteAlert?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(StopTravelCardText.phaseTitle(progress))
                .font(Organic.body(12.5, weight: .bold))
                .foregroundStyle(Organic.neutral900)
                .accessibilityAddTraits(.isHeader)
            if let explanation {
                Text(explanation)
                    .font(Organic.body(11.5))
                    .foregroundStyle(Organic.neutral800)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let routeAlert {
                Text(routeAlert.detail)
                    .font(Organic.body(11, weight: .medium))
                    .foregroundStyle(routeAlert.isFallback ? Organic.accent800 : Organic.neutral700)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
    }
}
