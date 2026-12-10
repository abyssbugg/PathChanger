import AppKit
import SwiftUI

/// The main window's title bar (UX-5). With only `.hiddenTitleBar` the close, minimise and
/// zoom buttons sit in the window's top-left corner, closer to the edge than in other Mac
/// apps. An empty unified toolbar under a transparent, title-less title bar makes AppKit
/// lay the buttons out further in and centred in the taller title bar, with the system's
/// own spacing. AppKit keeps that layout through resizing and full screen, so nothing is
/// re-applied and no button is moved by hand.
enum WindowChrome {
    static let toolbarIdentifier = NSToolbar.Identifier("PathChanger.windowChrome")

    /// The height of the title-bar band AppKit lays out for an empty unified toolbar
    /// (measured 52 pt on macOS 14 and later). The window's title-bar row has this height so
    /// the buttons sit vertically centred in it; a test checks the real window against it.
    static let titleBarHeight: CGFloat = 52

    /// WIN-1: the name the main window's frame is saved under, so its size and position come back on relaunch.
    static let frameAutosaveName = "PathChanger.mainWindow"

    /// AppKit saves autosaved frames in the standard defaults, which under the test host are the app's own
    /// domain (tests never write the user's preferences), so a hosted test run neither saves nor restores one.
    static func restoresFrame(hostingTests: Bool) -> Bool { !hostingTests }

    /// A saved frame fitted to today's screen: never below the minimum content size, never larger than the
    /// visible screen, and moved inside it (a display may have been removed or changed since it was saved).
    static func fittedFrame(_ saved: NSRect, minimum: CGSize, visible: NSRect) -> NSRect {
        guard visible.width > 0, visible.height > 0 else { return saved }
        let width = min(max(saved.width, minimum.width), max(visible.width, minimum.width))
        let height = min(max(saved.height, minimum.height), max(visible.height, minimum.height))
        let originX = min(max(saved.minX, visible.minX), max(visible.minX, visible.maxX - width))
        let originY = min(max(saved.minY, visible.minY), max(visible.minY, visible.maxY - height))
        return NSRect(x: originX, y: originY, width: width, height: height)
    }

    /// Restores the main window's saved frame and keeps saving it as the user moves and resizes it.
    @MainActor
    static func restoreFrame(of window: NSWindow) {
        guard restoresFrame(hostingTests: AppRuntimeEnvironment.isHostingTests),
              window.setFrameAutosaveName(frameAutosaveName),
              window.setFrameUsingName(frameAutosaveName),
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let fitted = fittedFrame(window.frame, minimum: WindowLayout.minimumContentSize, visible: visible)
        if fitted != window.frame { window.setFrame(fitted, display: false) }
    }

    /// Whether `window` already has this title bar.
    @MainActor
    static func isApplied(to window: NSWindow) -> Bool {
        window.toolbar?.identifier == toolbarIdentifier
    }

    @MainActor
    static func apply(to window: NSWindow) {
        // A borderless window has no buttons to place.
        guard window.styleMask.contains(.titled), !isApplied(to: window) else { return }
        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // AppKit can attach a new toolbar hidden (measured: no band, buttons at x 9); a
        // hidden toolbar lays out nothing, so it is shown explicitly.
        toolbar.isVisible = true
        restoreFrame(of: window)
    }
}

extension View {
    /// The window's title bar on one line (UX-5): applies `WindowChrome` to the hosting window
    /// and lets the content run under the transparent title bar, so the title-bar row holds
    /// the window buttons and no empty band sits above it.
    func installsWindowChrome() -> some View {
        background(WindowChromeInstaller()).ignoresSafeArea(.container, edges: .top)
    }
}

/// Applies `WindowChrome` to the window this view is placed in, once it has one.
struct WindowChromeInstaller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { InstallerView() }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class InstallerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { WindowChrome.apply(to: window) }
        }
    }
}
