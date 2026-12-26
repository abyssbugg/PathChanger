//
//  OrganicSlider.swift
//  PathChanger
//
//  Auto + range control from the pth mock.
//

import SwiftUI
import AppKit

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
