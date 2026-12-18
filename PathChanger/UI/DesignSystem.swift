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

    /// The other theme: what the title-bar theme button switches to (UX-6: its only control).
    var toggled: OrganicAppearance { self == .dark ? .light : .dark }
}

/// UI-001 / D8: the one minimum size for the main window and its content. The
/// window (`PathChangerApp`) and `ContentView` both size themselves with it, so
/// the window can never be resized below what the panels need. The audit saw the
/// panels clip when the window allowed 1100 points while the content asked for 1180.
/// WIN-2 (owner, queue v2 2026-12-08): the minimum is 800×560, and the location panel stays one row at
/// every width (`LocationRowPlan` compacts it; WIN-1's second row was rejected).
enum WindowLayout {
    static let minimumContentSize = CGSize(width: 800, height: 560)
    /// The window the one-row location panel was designed at (the minimum before WIN-1). The search
    /// field's growth is anchored here, so every layout at this width and wider is unchanged by WIN-1.
    static let oneRowDesignSize = CGSize(width: 1180, height: 760)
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

    /// The panel handle's resting place, with no card open: one inset from the map's leading edge.
    /// An open card carries the handle on its trailing edge instead (UX-7, `attachesPanelHandle`).
    static var panelHandleRestingLeading: CGFloat { inset }
}

/// The location panel's fixed geometry (UX-3b): one row of three sections; the mode card is placed right under it.
enum LocationPanelMetrics {
    static let inset: CGFloat = 6
    /// One row: the 44 pt search field and mode buttons plus the inset above and below.
    static let height: CGFloat = 56
    /// The least space between two sections.
    static let sectionGap: CGFloat = 10
    static let actionHeight: CGFloat = 30
    /// Search width: never below `searchMinWidth`; up to `searchBaseWidth` at the minimum window, growing by a
    /// quarter of any extra row width up to `searchMaxWidth`; the whole side while the field is focused.
    static let searchMinWidth: CGFloat = 240
    static let searchBaseWidth: CGFloat = 300
    static let searchMaxWidth: CGFloat = 420
    /// The row's width at the one-row design window (the map chrome keeps `Organic.space4` on each side).
    static let referenceRowWidth: CGFloat = WindowLayout.oneRowDesignSize.width - 2 * 16
    /// WIN-2 step 5: the search section collapsed to its magnifier button (44 pt button inside the section inset).
    static let collapsedSearchWidth: CGFloat = 56
    /// The status section (owner option 1, 2026-12-05): each cell's side padding, the space between the
    /// cells and the action buttons, and Saved & History at 32 pt (its hit area stays above 28 pt).
    static let statusCellPadding: CGFloat = 5
    static let statusSpacing: CGFloat = 4
    static let savedButtonSize: CGFloat = 32
    /// The Applied cell's place name is cut short with an ellipsis past this width (owner option 2).
    static let appliedValueMaxWidth: CGFloat = 160
}

/// The form of each section at a given row width; one row at every width (WIN-2, owner queue v2). Each step
/// applies only when the one before it does not fit, in this order (reversed as the row grows):
/// 1 status values without their titles (titles stay the tooltip and VoiceOver label), 2 icon-only Reapply and
/// Clear, 3 icon-only modes, 4 the short Applied value, then Connection as Ready plus its transport glyph,
/// 5 search collapsed to a magnifier button. The modes stay centred on the row, so search and status share equal
/// sides; only when even step 5 cannot fit centred (narrow windows) do they move toward search, by the least
/// amount that fits (Agent A, owner-delegated 2026-12-09: the status text is state truth, centring is layout).
/// A wider row gives the extra space to search and the gaps, never to bigger controls.
struct LocationRowPlan: Equatable {
    /// Most to least room: titles, values only, icon actions, then the Applied cell without its place name,
    /// then the Connection cell as Ready plus its measured-transport glyph (owner decision 2026-12-07).
    enum StatusForm: Int, CaseIterable, Hashable {
        case titled, valuesOnly, iconActions, appliedShort, connectionCompact

        /// AUDIT-18 item 2: once Reapply/Clear compact to icons, every narrower form keeps them icon-only.
        var usesIconActions: Bool { rawValue >= Self.iconActions.rawValue }
    }

    /// The ideal width of every form, measured from copies that are never shown.
    struct Widths: Equatable {
        var modesLabelled: CGFloat = 0
        var modesIconOnly: CGFloat = 0
        var status: [CGFloat] = Array(repeating: 0, count: StatusForm.allCases.count)

        /// The measured width of one status form (0 before measuring).
        func width(of form: StatusForm) -> CGFloat { form.rawValue < status.count ? status[form.rawValue] : 0 }
    }

    let status: StatusForm
    let modesIconOnly: Bool
    let searchWidth: CGFloat
    /// The width the modes leave for search (on their leading side).
    let side: CGFloat
    /// Step 5: search is a magnifier button that expands the field over its own section when used.
    var searchCollapsed = false
    /// How far the modes sit from the row's centre (negative: toward search); 0 whenever centring fits.
    var modesOffset: CGFloat = 0

    /// One compaction step: the status form, whether the modes are icons, whether search is its magnifier.
    struct Step: Equatable {
        let status: StatusForm
        let modesIconOnly: Bool
        let searchCollapsed: Bool
    }

    /// The compaction steps, most room first (WIN-2).
    static let steps: [Step] = [
        Step(status: .titled, modesIconOnly: false, searchCollapsed: false),
        Step(status: .valuesOnly, modesIconOnly: false, searchCollapsed: false),
        Step(status: .iconActions, modesIconOnly: false, searchCollapsed: false),
        Step(status: .iconActions, modesIconOnly: true, searchCollapsed: false),
        Step(status: .appliedShort, modesIconOnly: true, searchCollapsed: false),
        Step(status: .connectionCompact, modesIconOnly: true, searchCollapsed: false),
        Step(status: .connectionCompact, modesIconOnly: true, searchCollapsed: true)
    ]

    static func make(rowWidth: CGFloat, widths: Widths, searchFocused: Bool) -> LocationRowPlan {
        guard rowWidth > 0, widths.status.count == StatusForm.allCases.count else {
            return LocationRowPlan(status: .titled, modesIconOnly: false,
                                   searchWidth: LocationPanelMetrics.searchBaseWidth, side: .greatestFiniteMagnitude)
        }
        func side(_ modes: CGFloat) -> CGFloat { max(0, (rowWidth - modes) / 2 - LocationPanelMetrics.sectionGap) }
        let cap = min(LocationPanelMetrics.searchMaxWidth,
                      LocationPanelMetrics.searchBaseWidth + max(0, rowWidth - LocationPanelMetrics.referenceRowWidth) / 4)
        for step in steps {
            let available = side(step.modesIconOnly ? widths.modesIconOnly : widths.modesLabelled)
            let search = step.searchCollapsed ? LocationPanelMetrics.collapsedSearchWidth : LocationPanelMetrics.searchMinWidth
            guard available >= max(search, widths.status[step.status.rawValue]) else { continue }
            if step.searchCollapsed {
                return LocationRowPlan(status: step.status, modesIconOnly: true, searchWidth: LocationPanelMetrics.collapsedSearchWidth,
                                       side: available, searchCollapsed: true)
            }
            return LocationRowPlan(status: step.status, modesIconOnly: step.modesIconOnly,
                                   searchWidth: searchFocused ? available : min(available, cap), side: available)
        }
        // Step 6: the modes move toward search by the least amount the status needs; search keeps its field
        // while the side left to it holds the field's minimum, and collapses only below that.
        let centred = side(widths.modesIconOnly)
        let shift = min(max(0, widths.status[StatusForm.connectionCompact.rawValue] - centred),
                        max(0, centred - LocationPanelMetrics.collapsedSearchWidth))
        let leading = centred - shift
        let collapsed = leading < LocationPanelMetrics.searchMinWidth
        return LocationRowPlan(status: .connectionCompact, modesIconOnly: true,
                               searchWidth: collapsed ? LocationPanelMetrics.collapsedSearchWidth : (searchFocused ? leading : min(leading, cap)),
                               side: leading, searchCollapsed: collapsed, modesOffset: -shift)
    }
}

/// WIN-2 step 5: the collapsed search section; click it, or Tab to it and press Return or Space, to open the field.
struct CollapsedSearchButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Organic.neutral700)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Organic.bg))
                .overlay(Circle().strokeBorder(Organic.neutral300, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L10n.Accessibility.searchPlaceholder)
        .accessibilityLabel(L10n.Accessibility.search)
        .padding(LocationPanelMetrics.inset)
        .locationSection("locationBar.search")
    }
}

/// Offers its content at most `maxWidth`, also inside `fixedSize()` (which offers no width at all), so a
/// one-line text ends in an ellipsis instead of growing the row (the Applied cell's place name, UX-3b).
struct MaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

#if DEBUG
/// What the row last decided, for the UX-3b layout tests.
struct LocationRowRecord: Equatable {
    let rowWidth: CGFloat
    let widths: LocationRowPlan.Widths
    let searchFocused: Bool
    let plan: LocationRowPlan
}
#endif

extension View {
    /// Reports this view's width now and whenever it changes (UX-3b row measurements).
    func reportsWidth(_ action: @escaping (CGFloat) -> Void) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { action(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in action(width) }
            }
        )
    }

    /// One section of the location row (UX-3b): its content's width, the row's height, and its own
    /// background, border and shadow; its frame is recorded under `key` in debug builds.
    func locationSection(_ key: String?) -> some View {
        frame(height: LocationPanelMetrics.height)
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
    /// Every recorded frame of the content view's current tree after its latest layout pass (a preference,
    /// so a view that is gone, or another window's view, can leave nothing behind).
    static var settled: [String: CGRect] = [:]
    static var locationRow: LocationRowRecord?
}

struct MapOverlayFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, next in next }
    }
}
#endif

/// UX-3b owner decision (2026-12-06): the search field takes focus only from the user — a click or a key
/// (Tab) — never by itself when the window opens, so the row keeps its resting layout at launch.
/// AUDIT-18 item 1: explicit `Location › Set Location…` (⌘L) requests expand and focus search,
/// never behind the Settings panel.
enum SearchFocusPolicy {
    struct FocusRequestResult: Equatable {
        let shouldExpand: Bool
        let shouldRequestFocus: Bool
        let shouldFocusImmediately: Bool

        static let ignored = FocusRequestResult(
            shouldExpand: false,
            shouldRequestFocus: false,
            shouldFocusImmediately: false
        )
    }

    struct FocusChangeResult: Equatable {
        let shouldClearPendingRequest: Bool
        let shouldRejectFocus: Bool
        let shouldCollapseSearch: Bool
    }

    static func acceptsFocus(during event: NSEvent.EventType?) -> Bool {
        guard let event else { return false }
        return [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown].contains(event)
    }

    static func resolveFocusRequest(
        showSettings: Bool, isSettingsPanelShown: Bool, isSearchCollapsed: Bool, isSearchExpanded: Bool
    ) -> FocusRequestResult {
        guard !showSettings, !isSettingsPanelShown else { return .ignored }
        return FocusRequestResult(shouldExpand: true, shouldRequestFocus: true,
                                  shouldFocusImmediately: !isSearchCollapsed || isSearchExpanded)
    }

    static func resolveFocusChange(
        focused: Bool, wasRequested: Bool, currentEvent: NSEvent.EventType?
    ) -> FocusChangeResult {
        if focused {
            return FocusChangeResult(shouldClearPendingRequest: true,
                                     shouldRejectFocus: !wasRequested && !acceptsFocus(during: currentEvent),
                                     shouldCollapseSearch: false)
        }
        return FocusChangeResult(shouldClearPendingRequest: false, shouldRejectFocus: false,
                                 shouldCollapseSearch: !wasRequested)
    }

    static func resolveLayoutTransition(
        isSearchCollapsed: Bool, isSearchExpanded: Bool, isSearchFocused: Bool,
        searchFocusRequested: Bool, isSettingsOpen: Bool
    ) -> FocusRequestResult {
        guard !isSettingsOpen, isSearchFocused || searchFocusRequested else { return .ignored }
        if isSearchCollapsed {
            return FocusRequestResult(shouldExpand: true, shouldRequestFocus: true, shouldFocusImmediately: isSearchExpanded)
        }
        return FocusRequestResult(shouldExpand: false, shouldRequestFocus: true, shouldFocusImmediately: true)
    }
}

extension View {
    /// Records this overlay's frame under `key` in debug builds (`MapOverlayFrames`).
    @ViewBuilder
    func recordsMapOverlayFrame(_ key: String?) -> some View {
#if DEBUG
        if let key {
            background(
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .global)
                    Color.clear
                        .preference(key: MapOverlayFramesKey.self, value: [key: frame])
                        .onAppear { MapOverlayFrames.frames[key] = frame }
                        .onChange(of: frame) { _, newFrame in MapOverlayFrames.frames[key] = newFrame }
                        .onDisappear { MapOverlayFrames.frames[key] = nil }
                }
            )
        } else {
            self
        }
#else
        self
#endif
    }

    /// Collects the frames recorded below into `MapOverlayFrames.settled` in debug builds.
    @ViewBuilder
    func collectsMapOverlayFrames() -> some View {
#if DEBUG
        onPreferenceChange(MapOverlayFramesKey.self) { MapOverlayFrames.settled = $0 }
#else
        self
#endif
    }

    /// UI-005: the mode card's place in the map area (`ModeContextCard.placementInsets`).
    func modeCardPlacement() -> some View {
        recordsMapOverlayFrame("modeCard").padding(ModeContextCard.placementInsets)
    }

    /// UI-005: the panel handle at rest, with no card open: one inset from the map's leading edge.
    func restingPanelHandlePlacement() -> some View {
        recordsMapOverlayFrame("panelHandle")
            .padding(.leading, MapOverlayLayout.panelHandleRestingLeading)
    }

    /// UX-7 (ux-batch addendum-1): an open card, the mode card or the Saved card, carries the panel handle
    /// on its trailing edge with no gap, centred on the card, so the card appears to come out of the handle.
    func attachesPanelHandle<Handle: View>(_ handle: Handle) -> some View {
        overlay(alignment: .trailing) {
            handle
                .recordsMapOverlayFrame("panelHandle")
                .alignmentGuide(HorizontalAlignment.trailing) { $0[.leading] }
        }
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

// MARK: - UX-3b location row cells (moved from ContentView.swift so that file stays under its size limit)

/// Connection, Location, Movement and Applied, side by side, split by hairlines: a dot in
/// the state's tone, a small label, the value. Equatable on what it shows.
/// Reapply and Clear: icon and title, or icon-only in the compact row (UX-3b step b); the buttons keep
/// their VoiceOver labels and tooltips either way.
struct LocationActionLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            if !iconOnly {
                configuration.title
            }
        }
    }
}

struct LocationStatusStrip: View, Equatable {
    struct Cell: Equatable {
        let titleKey: String
        let value: String
        let tone: Color
        let localizationKey: String
        let id: String
        /// The tooltip; the title when nil.
        var help: String?
        /// The VoiceOver value; the shown value when nil.
        var accessibilityValue: String?
        /// Past this width the value ends in an ellipsis (the Applied cell's place name).
        var valueMaxWidth: CGFloat?
        /// A symbol after the value (the compact Connection cell's measured transport).
        var glyph: String?
    }

    static let noCoordinate = "None"

    let cells: [Cell]
    /// False in the compact form (UX-3b step a): the dot and value only; the title stays the VoiceOver
    /// label and the tooltip.
    var showsTitles = true
    /// Records each cell's frame as `status.<id>` in debug builds (the shown strip, not the measuring copies).
    var recordsFrames = false

    var body: some View {
#if DEBUG
        // swiftlint:disable:next redundant_discardable_let - a view builder accepts only `let _ =` for a statement
        let _ = GUIRenderCounts.statusPanel += 1
#endif
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                if index > 0 {
                    Rectangle().fill(Organic.neutral300).frame(width: 1, height: 24)
                        .accessibilityHidden(true)
                }
                statusChip(cell)
            }
        }
        .fixedSize()
        // UI-008: one named group, so VoiceOver announces where the status fields start.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.Accessibility.locationStatus)
    }

    private func statusChip(_ cell: Cell) -> some View {
        let title = NSLocalizedString(cell.titleKey, comment: "Location status domain")
        let accessibilityValue = cell.accessibilityValue ?? cell.value
        return VStack(alignment: .leading, spacing: 1) {
            if showsTitles {
                Text(title)
                    .font(Organic.body(10, weight: .semibold))
                    .foregroundStyle(Organic.neutral700)
            }
            HStack(spacing: 6) {
                Circle().fill(cell.tone).frame(width: 7, height: 7)
                MaxWidthLayout(maxWidth: cell.valueMaxWidth ?? .greatestFiniteMagnitude) {
                    Text(cell.value)
                        .font(Organic.body(12, weight: .semibold))
                        .foregroundStyle(cell.value == Self.noCoordinate ? Organic.neutral700 : Organic.neutral900)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .monospacedDigit()
                }
                if let glyph = cell.glyph {
                    Image(systemName: glyph)
                        .font(Organic.body(10.5, weight: .semibold))
                        .foregroundStyle(Organic.neutral700)
                }
            }
        }
        .padding(.horizontal, LocationPanelMetrics.statusCellPadding)
        .recordsMapOverlayFrame(recordsFrames ? "status.\(cell.id)" : nil)
        .help(cell.help ?? title)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(cell.id)
        .accessibilityLabel(NSLocalizedString(cell.localizationKey, comment: "Location status field"))
        .accessibilityValue(accessibilityValue)
    }
}

/// The Applied cell's short value, tooltip and VoiceOver value, and the coordinate text of the map footer
/// (UX-3b owner option 2, 2026-12-05). Nothing about state truth changes: without an acknowledged
/// coordinate the cell reads None exactly as before.
struct AppliedLocationText: Equatable {
    let value: String
    let help: String
    let accessibilityValue: String

    /// The full coordinate, as the map footer shows it.
    static func coordinate(_ coordinate: LocationCoordinate) -> String {
        String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)
    }

    /// `showsName` false is the row's last Applied step: the value reads Applied, the name stays in the
    /// tooltip and VoiceOver (and the map footer).
    init(coordinate: LocationCoordinate?, placeName: String?, showsName: Bool = true) {
        let title = NSLocalizedString("location.status.domain.applied", comment: "Location status domain")
        guard let coordinate else {
            value = LocationStatusStrip.noCoordinate
            help = title
            accessibilityValue = LocationStatusStrip.noCoordinate
            return
        }
        let full = Self.coordinate(coordinate)
        if let name = placeName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            value = showsName ? name : title
            help = "\(title): \(name), \(full)"
            accessibilityValue = "\(name), \(full)"
        } else {
            value = title
            help = "\(title): \(full)"
            accessibilityValue = full
        }
    }
}

/// The Connection cell (UX-3b owner decision 2026-12-07). Its compact form, used only when the status
/// section still does not fit, reads Ready plus a glyph of the MEASURED transport: a cable only when the
/// receipt proves USB, Wi-Fi only when it proves Wi-Fi, a question mark when unknown (P0-1). The full label
/// is always the tooltip and the VoiceOver value; a connection that is not a confirmed Ready keeps its text.
struct ConnectionCellText: Equatable {
    let value: String
    let glyph: String?
    let help: String
    let accessibilityValue: String

    static func glyph(for transport: MeasuredTransport) -> String {
        switch transport {
        case .usb: return "cable.connector"
        case .network: return "wifi"
        case .unknown: return "questionmark.circle"
        }
    }

    init(label: String, readyTransport: MeasuredTransport?, compact: Bool) {
        let title = NSLocalizedString("location.status.domain.connection", comment: "Location status domain")
        help = "\(title): \(label)"
        accessibilityValue = label
        if compact, let readyTransport {
            value = NSLocalizedString("location.status.connection.ready.short", comment: "Connection ready, compact")
            glyph = Self.glyph(for: readyTransport)
        } else {
            value = label
            glyph = nil
        }
    }
}

/// Hands `content` the resolver's current place name, and redraws it when the name changes; nil
/// without a resolver (tests and previews).
struct PlaceNameReader<Content: View>: View {
    let resolver: PlaceNameResolver?
    @ViewBuilder let content: (String?) -> Content

    var body: some View {
        if let resolver {
            Observing(resolver: resolver, content: content)
        } else {
            content(nil)
        }
    }

    private struct Observing: View {
        @ObservedObject var resolver: PlaceNameResolver
        let content: (String?) -> Content

        var body: some View { content(resolver.placeName) }
    }
}
