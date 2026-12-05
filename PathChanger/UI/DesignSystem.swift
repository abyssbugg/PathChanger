//
//  DesignSystem.swift
//  PathChanger
//
//  Organic design tokens from the pth mock.
//

import SwiftUI
import AppKit
import CoreText

enum OrganicAppearance: String, CaseIterable, Identifiable {
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme {
        self == .dark ? .dark : .light
    }

    static func persisted(_ rawValue: String?) -> OrganicAppearance {
        rawValue.flatMap(OrganicAppearance.init(rawValue:)) ?? .light
    }
}

/// UI-001 / D8: the one minimum size for the main window and its content. The
/// window (`PathChangerApp`) and `ContentView` both size themselves with it, so
/// the window can never be resized below what the panels need. The audit saw the
/// panels clip when the window allowed 1100 points while the content asked for 1180.
enum WindowLayout {
    static let minimumContentSize = CGSize(width: 1180, height: 760)
}

/// UI-005: where overlays sit on the map. One inset separates every overlay from the
/// map's edges and from its neighbours. Measured on 598ac22 (1180×760 and 1800×1100,
/// Light and Dark alike): MapKit drew its pitch control on top of the zoom buttons, the
/// panel handle sat at x = 0 under an open card, and the joystick dial and a tall card
/// covered MapKit's Apple Maps logo and Legal link.
enum MapOverlayLayout {
    /// Gap between a map overlay and the map's edge or a neighbouring overlay.
    static let inset: CGFloat = Organic.space4
    /// Width of the mode card and the Saved card.
    static let cardWidth: CGFloat = 336
    /// MapKit's attribution row (Apple Maps logo and Legal) at the map's bottom-leading
    /// corner: on 598ac22 the logo starts 36 pt above the map's bottom edge.
    /// `GUIArrangementSnapshotTests` measures the real MapKit views, so a MapKit change
    /// fails a test instead of hiding the attribution.
    static let attributionRowHeight: CGFloat = 36
    /// Bottom margin for overlays at the map's bottom-leading corner: above the
    /// attribution row, one inset clear of it.
    static var bottomLeadingClearance: CGFloat { attributionRowHeight + inset }

    /// The panel handle: one inset from the map's leading edge, or one inset beside an
    /// open card so the card never covers it.
    static func panelHandleLeading(panelOpen: Bool) -> CGFloat {
        panelOpen ? ModeContextCard.placementInsets.leading + cardWidth + inset : inset
    }
}

/// The location panel's fixed geometry: the mode card is placed right under it.
enum LocationPanelMetrics {
    static let maxWidth: CGFloat = 820
    static let inset: CGFloat = 6
    /// 44 pt search field and mode buttons, plus the inset above and below.
    static let searchBarHeight: CGFloat = 56
    static let modeBarHeight: CGFloat = 56
    static let statusRowHeight: CGFloat = 46
    static let barSpacing: CGFloat = 8
    static let actionHeight: CGFloat = 30
    /// Search bar, mode bar and status bar, barSpacing apart (UX-3): 174 pt.
    static let height: CGFloat = searchBarHeight + barSpacing + modeBarHeight + barSpacing + statusRowHeight
}

extension View {
    /// One bar of the location panel (UX-3): the panel's full width, a fixed height, and its
    /// own background, border and shadow; its frame is recorded under `key` in debug builds.
    func locationBar(_ key: String, height: CGFloat) -> some View {
        frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background(RoundedRectangle(cornerRadius: Organic.radiusMD, style: .continuous).fill(Organic.neutral100))
            .overlay(RoundedRectangle(cornerRadius: Organic.radiusMD, style: .continuous).strokeBorder(Organic.neutral300, lineWidth: 1))
            .shadow(color: Organic.shadow.opacity(0.10), radius: 10, y: 3)
            .recordsMapOverlayFrame(key)
    }
}

#if DEBUG
/// Frames of the map overlays in window coordinates, for the overlay layout tests.
@MainActor
enum MapOverlayFrames {
    static var frames: [String: CGRect] = [:]
}
#endif

extension View {
    /// Records this overlay's frame under `key` in debug builds (`MapOverlayFrames`).
    @ViewBuilder
    func recordsMapOverlayFrame(_ key: String) -> some View {
#if DEBUG
        background(
            GeometryReader { proxy in
                let frame = proxy.frame(in: .global)
                Color.clear
                    .onAppear { MapOverlayFrames.frames[key] = frame }
                    .onChange(of: frame) { _, newFrame in MapOverlayFrames.frames[key] = newFrame }
            }
        )
#else
        self
#endif
    }

    /// UI-005: the mode card's place in the map area (`ModeContextCard.placementInsets`).
    func modeCardPlacement() -> some View {
        recordsMapOverlayFrame("modeCard").padding(ModeContextCard.placementInsets)
    }

    /// UI-005: the panel handle's place: one inset from the map's leading edge, or one
    /// inset beside an open card (`MapOverlayLayout.panelHandleLeading`).
    func panelHandlePlacement(panelOpen: Bool) -> some View {
        recordsMapOverlayFrame("panelHandle")
            .padding(.leading, MapOverlayLayout.panelHandleLeading(panelOpen: panelOpen))
    }
}

enum Organic {
    static let bg = Color(lightHex: 0xF5EAD8, darkHex: 0x1A1714)
    static let surface = Color(lightHex: 0xEBDDC5, darkHex: 0x241F1B)
    static let text = Color(lightHex: 0x201E1D, darkHex: 0xF5EAD8)

    static let neutral100 = Color(lightHex: 0xF9F4ED, darkHex: 0x241F1B)
    static let neutral200 = Color(lightHex: 0xEEE7DB, darkHex: 0x2E2822)
    static let neutral300 = Color(lightHex: 0xDCD3C4, darkHex: 0x3D352D)
    static let neutral400 = Color(lightHex: 0xC0B6A5, darkHex: 0x544A3F)
    static let neutral500 = Color(lightHex: 0xA19786, darkHex: 0x6F6455)
    static let neutral600 = Color(lightHex: 0x82796A, darkHex: 0x9C9081)
    static let neutral700 = Color(lightHex: 0x645C50, darkHex: 0xC0B4A2)
    static let neutral800 = Color(lightHex: 0x474238, darkHex: 0xDDD2C0)
    static let neutral900 = Color(lightHex: 0x2E2B25, darkHex: 0xF5EAD8)
    static let shadow = Color(lightHex: 0x2E2B25, darkHex: 0x000000)

    static let accent = Color(lightHex: 0xC67139, darkHex: 0xD8834F)
    /// Dark ink with at least 4.5:1 contrast on every accent button surface.
    static let accentInk = Color(lightHex: 0x080604, darkHex: 0x080604)
    static let accent100 = Color(lightHex: 0xFFF2EB, darkHex: 0x33231A)
    static let accent200 = Color(lightHex: 0xFFE1D0, darkHex: 0x482D1F)
    static let accent300 = Color(lightHex: 0xFFC6A5, darkHex: 0x6B4028)
    static let accent400 = Color(lightHex: 0xF6A06B, darkHex: 0x8C5330)
    static let accent500 = Color(lightHex: 0xD67F48, darkHex: 0xB2663A)
    static let accent600 = Color(lightHex: 0xB2622D, darkHex: 0xCD7B46)
    static let accent700 = Color(lightHex: 0x8C491A, darkHex: 0xE39A6D)
    static let accent800 = Color(lightHex: 0x643312, darkHex: 0xF0B995)
    static let accent900 = Color(lightHex: 0x402310, darkHex: 0xF8D6BD)

    static let sage = Color(lightHex: 0x7A8A5E, darkHex: 0x93A870)
    static let sage100 = Color(lightHex: 0xF0FAE1, darkHex: 0x232719)
    static let sage200 = Color(lightHex: 0xE1EECC, darkHex: 0x2D3320)
    static let sage300 = Color(lightHex: 0xCCDBB2, darkHex: 0x3F4A2C)
    static let sage400 = Color(lightHex: 0xAABD88, darkHex: 0x5B6B40)
    static let sage500 = Color(lightHex: 0x8FA36C, darkHex: 0x778A55)
    static let sage600 = Color(lightHex: 0x728157, darkHex: 0x93A870)
    static let sage700 = Color(lightHex: 0x56633F, darkHex: 0xB0C48C)
    static let sage800 = Color(lightHex: 0x3D472B, darkHex: 0xC9DBAA)
    static let sage900 = Color(lightHex: 0x272E1B, darkHex: 0xE1EECC)

    static let radiusSM: CGFloat = 8
    static let radiusMD: CGFloat = 16
    static let radiusLG: CGFloat = 28

    static let headingName = "Caprasimo"
    static let bodyName = "Figtree"

    static func heading(_ size: CGFloat) -> Font {
        .custom(headingName, size: size)
    }

    static let danger = Color(lightHex: 0xB94A43, darkHex: 0xE8877E)
    /// Blue fill behind white button labels (white text meets 4.5:1 in both appearances).
    static let actionBlue = Color(lightHex: 0x0A5FCC, darkHex: 0x1766D8)
    /// Status hues for text and icons on system window backgrounds (4.5:1 in both appearances).
    static let statusGreen = Color(lightHex: 0x1E7B34, darkHex: 0x30D158)
    static let statusOrange = Color(lightHex: 0xA65A00, darkHex: 0xFF9F0A)
    static let statusRed = Color(lightHex: 0xC41E1E, darkHex: 0xFF6961)
    static let statusBlue = Color(lightHex: 0x0A5FCC, darkHex: 0x64A8FF)
    static let statusYellow = Color(lightHex: 0x806500, darkHex: 0xFFD60A)

    static func body(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func registerFonts() {
        let names = ["Caprasimo-Regular.ttf"]
        for name in names {
            let urls = [
                Bundle.main.url(forResource: name, withExtension: nil),
                Bundle.main.url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension),
                Bundle.main.resourceURL?.appendingPathComponent("Fonts/\(name)"),
                Bundle.main.resourceURL?.appendingPathComponent(name)
            ]
            for url in urls.compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                break
            }
        }
    }
}

extension Color {
    static let appPrimary = Organic.accent
    static let appSecondary = Organic.sage
    static let appBackground = Organic.bg
    static let appSurface = Organic.surface
    static let modernBlue = Organic.accent
    static let modernPurple = Organic.accent600
    static let modernDarkSurface = Organic.surface
    static let modernDarkBackground = Organic.bg
}

struct AppFont {
    static let title = Organic.heading(28)
    static let heading = Organic.body(20, weight: .semibold)
    static let body = Organic.body(15)
    static let caption = Organic.body(12, weight: .medium)
    static let monospace = Organic.mono(14)
}

struct GlassCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Organic.neutral100)
            .clipShape(RoundedRectangle(cornerRadius: Organic.radiusMD, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Organic.radiusMD, style: .continuous)
                    .stroke(Organic.neutral300, lineWidth: 1)
            )
            .shadow(color: Organic.shadow.opacity(0.12), radius: 10, y: 3)
    }
}

struct PrimaryButtonModifier: ViewModifier {
    var isDisabled: Bool = false

    func body(content: Content) -> some View {
        content
            .font(Organic.body(12.5, weight: .bold))
            .foregroundStyle(Organic.neutral100)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(isDisabled ? Organic.neutral400 : Organic.accent600)
            .clipShape(Capsule())
    }
}

extension View {
    func glassCard() -> some View {
        modifier(GlassCardModifier())
    }

    func primaryButtonStyle(isDisabled: Bool = false) -> some View {
        modifier(PrimaryButtonModifier(isDisabled: isDisabled))
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255,
            green: Double((hex >> 08) & 0xff) / 255,
            blue: Double((hex >> 00) & 0xff) / 255,
            opacity: alpha
        )
    }

    init(lightHex: UInt, darkHex: UInt) {
        let dynamic = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? darkHex : lightHex)
        }
        self.init(nsColor: dynamic)
    }
}

private extension NSColor {
    convenience init(hex: UInt) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: 1
        )
    }
}

enum OrganicGlyph {
    case phone
    case shieldCheck
    case sun
    case moon
    case settings
    case teleport
    case jump
    case twoSpot
    case multiSpot
    case joystick
}

/// Native rendering of the canonical mock's 24×24 stroked SVG glyphs.
struct OrganicGlyphView: View {
    let glyph: OrganicGlyph
    var size: CGFloat = 15
    var lineWidth: CGFloat = 2.75

    var body: some View {
        Canvas { context, canvasSize in
            let scale = min(canvasSize.width, canvasSize.height) / 24
            let offset = CGPoint(
                x: (canvasSize.width - 24 * scale) / 2,
                y: (canvasSize.height - 24 * scale) / 2
            )
            let point: (CGFloat, CGFloat) -> CGPoint = { x, y in
                CGPoint(x: offset.x + x * scale, y: offset.y + y * scale)
            }
            let rect: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect = { x, y, width, height in
                CGRect(x: offset.x + x * scale, y: offset.y + y * scale, width: width * scale, height: height * scale)
            }
            let stroke = StrokeStyle(lineWidth: lineWidth * scale, lineCap: .round, lineJoin: .round)
            func outline(_ path: Path) { context.stroke(path, with: .foreground, style: stroke) }
            func fill(_ path: Path) { context.fill(path, with: .foreground) }
            func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, filled: Bool = false) {
                let path = Path(ellipseIn: rect(x - radius, y - radius, radius * 2, radius * 2))
                if filled { fill(path) } else { outline(path) }
            }

            switch glyph {
            case .phone:
                var path = Path(roundedRect: rect(6.5, 2.5, 11, 19), cornerRadius: 2.8 * scale)
                path.move(to: point(10.6, 5.4)); path.addLine(to: point(13.4, 5.4)); outline(path)
            case .shieldCheck:
                var path = Path()
                path.move(to: point(12, 3)); path.addLine(to: point(5, 6)); path.addLine(to: point(5, 11))
                path.addCurve(to: point(12, 21), control1: point(5, 15.5), control2: point(8, 19))
                path.addCurve(to: point(19, 11), control1: point(16, 19), control2: point(19, 15.5))
                path.addLine(to: point(19, 6)); path.closeSubpath()
                path.move(to: point(9.5, 12)); path.addLine(to: point(11.3, 13.8)); path.addLine(to: point(15, 10)); outline(path)
            case .sun:
                circle(12, 12, 4)
                var path = Path()
                [(12,2,12,4),(12,20,12,22),(4.9,4.9,6.3,6.3),(17.7,17.7,19.1,19.1),
                 (2,12,4,12),(20,12,22,12),(4.9,19.1,6.3,17.7),(17.7,6.3,19.1,4.9)].forEach { a,b,c,d in
                    path.move(to: point(a,b)); path.addLine(to: point(c,d))
                }
                outline(path)
            case .moon:
                var path = Path()
                path.move(to: point(20, 14.5))
                path.addCurve(to: point(9.5, 4), control1: point(14.2, 15.4), control2: point(8.6, 9.8))
                path.addCurve(to: point(20, 14.5), control1: point(4.2, 7.7), control2: point(9.5, 22.8)); outline(path)
            case .settings:
                var path = Path()
                [(4,6,13,6),(17,6,20,6),(4,12,7,12),(11,12,20,12),(4,18,13,18),(17,18,20,18)].forEach { a,b,c,d in
                    path.move(to: point(a,b)); path.addLine(to: point(c,d))
                }
                outline(path); circle(15, 6, 2); circle(9, 12, 2); circle(15, 18, 2)
            case .teleport:
                circle(12, 12, 3.2); circle(12, 12, 7.4)
                var path = Path()
                [(12,1.6,12,4.8),(12,19.2,12,22.4),(1.6,12,4.8,12),(19.2,12,22.4,12)].forEach { a,b,c,d in
                    path.move(to: point(a,b)); path.addLine(to: point(c,d))
                }
                outline(path)
            case .jump:
                circle(12, 12, 2.1, filled: true)
                var path = Path()
                [(12,7.4,12,2.8),(12,2.8,9.8,5),(12,2.8,14.2,5),(12,16.6,12,21.2),
                 (12,21.2,9.8,19),(12,21.2,14.2,19),(7.4,12,2.8,12),(2.8,12,5,9.8),
                 (2.8,12,5,14.2),(16.6,12,21.2,12),(21.2,12,19,9.8),(21.2,12,19,14.2)].forEach { a,b,c,d in
                    path.move(to: point(a,b)); path.addLine(to: point(c,d))
                }
                outline(path)
            case .twoSpot:
                var path = Path()
                path.move(to: point(4.5, 7.5)); path.addLine(to: point(13.5, 7.5))
                path.addCurve(to: point(13.5, 13.5), control1: point(17.5, 7.5), control2: point(17.5, 13.5))
                path.addLine(to: point(8.5, 13.5))
                path.addCurve(to: point(8.5, 19.5), control1: point(4.5, 13.5), control2: point(4.5, 19.5))
                path.addLine(to: point(19.5, 19.5)); outline(path)
                circle(4.5, 7.5, 1.9, filled: true); circle(19.5, 19.5, 1.9, filled: true)
            case .multiSpot:
                var path = Path()
                path.move(to: point(4.5, 6)); path.addLine(to: point(14, 6)); path.addLine(to: point(14, 18)); path.addLine(to: point(19.5, 18)); outline(path)
                circle(4.5, 6, 2, filled: true); circle(14, 12, 2, filled: true); circle(19.5, 18, 2, filled: true)
            case .joystick:
                circle(12, 6.2, 3)
                var path = Path()
                path.move(to: point(12, 9.2)); path.addLine(to: point(12, 15.6))
                path.move(to: point(5.4, 20.4)); path.addCurve(to: point(18.6, 20.4), control1: point(5.4, 14), control2: point(18.6, 14)); outline(path)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Shared controls (GUI arrangement 2026-11-04)

extension Organic {
    /// One spacing rhythm for the chrome: 4, 8, 12, 16.
    static let space1: CGFloat = 4
    static let space2: CGFloat = 8
    static let space3: CGFloat = 12
    static let space4: CGFloat = 16
    /// Controls in one row share one height.
    static let controlHeight: CGFloat = 32
    /// Inner groups step down from the 16 pt cards.
    static let radiusGroup: CGFloat = 10
}

/// Mutually exclusive choices on a recessed capsule track: the selected one is a raised
/// segment. Used for the connection choice, appearance, units and the like, so every
/// segmented choice in the app looks and sizes the same.
struct OrganicSegmented<Option: Hashable>: View {
    let options: [Option]
    /// Nil when the setting in use is none of these options.
    let selection: Option?
    var height: CGFloat = 28
    var fillsWidth = false
    let title: (Option) -> String
    var icon: (Option) -> String? = { _ in nil }
    let onSelect: (Option) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { onSelect(option) } label: {
                    HStack(spacing: 5) {
                        if let symbol = icon(option) {
                            Image(systemName: symbol)
                                .font(.system(size: 10, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        Text(title(option))
                            .font(Organic.body(11, weight: selected ? .bold : .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? Organic.accent800 : Organic.neutral800)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: fillsWidth ? .infinity : nil)
                    .frame(height: height - 4)
                    .background(Capsule().fill(selected ? Organic.neutral100 : Color.clear))
                    .shadow(color: selected ? Organic.shadow.opacity(0.10) : .clear, radius: 1.5, y: 1)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title(option))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Organic.neutral300))
    }
}

/// A sentence-case group title, with an optional trailing value or control.
struct OrganicGroupHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(Organic.body(12, weight: .bold))
                .foregroundStyle(Organic.neutral800)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            trailing()
        }
    }
}

extension OrganicGroupHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

// MARK: - Panel scroll view with always-visible scroll bars (UI-002/UI-003)

/// The scroll region of a panel that can overflow (the mode cards and the Settings panel).
/// Owner decision 2026-12-01: these regions keep a classic, always-visible scroll bar,
/// overriding the system "show scroll bars when scrolling" preference here only, so an
/// overflowing panel always shows there is more. `.scrollIndicators(.visible)` alone leaves
/// the overlay scroller auto-hiding (measured), so an anchor inside the content finds the
/// backing `NSScrollView` and re-applies the style whenever the system preference changes.
struct PersistentScrollView<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content.background(PersistentScrollBarsAnchor())
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.visible)
    }
}

private struct PersistentScrollBarsAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ nsView: AnchorView, context: Context) { nsView.apply() }

    final class AnchorView: NSView {
        private var styleObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard styleObserver == nil, window != nil else { return }
            styleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let scroll = enclosingScrollView else { return }
            if scroll.scrollerStyle != .legacy { scroll.scrollerStyle = .legacy }
            if scroll.autohidesScrollers { scroll.autohidesScrollers = false }
        }

        deinit {
            if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) }
        }
    }
}
