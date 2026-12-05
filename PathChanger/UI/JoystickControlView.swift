//
//  JoystickControlView.swift
//  PathChanger
//
//  On-map joystick from the pth mock.
//

import SwiftUI
import AppKit

/// What the joystick's app-local arrow-key monitor does with a key event. While the
/// centred Settings panel is shown the keys are the panel's, never the phone's; a key
/// still held from before is released once, so the phone stops (review 2026-11-04 round
/// 2 issue 8). Pure so the rules are testable.
struct JoystickKeyRouter {
    enum Action: Equatable {
        /// Not the joystick's: the event goes on to the window.
        case passThrough
        case steer(CGPoint)
        case release
    }

    static let directions: [UInt16: CGPoint] = [
        126: CGPoint(x: 0, y: 1),
        125: CGPoint(x: 0, y: -1),
        123: CGPoint(x: -1, y: 0),
        124: CGPoint(x: 1, y: 0)
    ]

    /// Arrow keys pressed while steering and not yet released.
    private(set) var heldKeys: Set<UInt16> = []

    mutating func handle(keyCode: UInt16, isKeyDown: Bool, context: JoystickKeyContext) -> Action {
        guard let direction = Self.directions[keyCode] else { return .passThrough }
        if context.blocksSteering {
            if isKeyDown {
                // A key still held from before the UI took the arrows stops the phone
                // once; every later event belongs to the UI (F-15.4).
                guard !heldKeys.isEmpty else { return .passThrough }
                heldKeys.removeAll()
                return .release
            }
            if heldKeys.remove(keyCode) != nil { return .release }
            return .passThrough
        }
        if isKeyDown {
            heldKeys.insert(keyCode)
            return .steer(direction)
        }
        // The release of a key that steered always reaches the joystick.
        if heldKeys.remove(keyCode) != nil { return .release }
        return .release
    }
}

/// Where an arrow-key event lands. Any flag that is not explicitly safe blocks
/// steering: the arrow keys belong to the UI — a text field's caret, a shortcut, another
/// window, a sheet or the Settings panel — never the phone (F-15.4).
struct JoystickKeyContext: Equatable {
    var settingsPanelShown = false
    var firstResponderIsTextInput = false
    var hasModifierKeys = false
    var isJoystickWindow = false

    var blocksSteering: Bool {
        settingsPanelShown || firstResponderIsTextInput || hasModifierKeys || !isJoystickWindow
    }
}

struct JoystickControlView: View {
    @State private var joystickWindow: NSWindow?
    @EnvironmentObject var appState: AppState
    @State private var knobPosition: CGPoint = .zero
    @GestureState private var dragOffset: CGSize = .zero
    @State private var keyMonitor: Any?
    @State private var keyRouter = JoystickKeyRouter()

    private let outerRadius: CGFloat = 66
    private let innerRadius: CGFloat = 23

    var body: some View {
        ZStack {
            Circle()
                .fill(Organic.neutral100.opacity(0.82))
                .overlay(Circle().stroke(Organic.neutral400, lineWidth: 1))
                .shadow(color: Organic.shadow.opacity(0.16), radius: 10, y: 3)

            Circle()
                .stroke(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .foregroundStyle(Organic.neutral400)
                .padding(18)

            Circle()
                .fill(Organic.accent600)
                .frame(width: innerRadius * 2, height: innerRadius * 2)
                .shadow(color: Organic.shadow.opacity(0.2), radius: 6, y: 2)
                .overlay(
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Organic.neutral100)
                )
                .offset(x: knobPosition.x + dragOffset.width, y: knobPosition.y + dragOffset.height)
                .gesture(
                    DragGesture()
                        .updating($dragOffset) { value, state, _ in
                            let maxOffset = outerRadius - innerRadius
                            let rawX = value.translation.width
                            let rawY = value.translation.height
                            let distance = sqrt(rawX * rawX + rawY * rawY)
                            let clamped = min(distance, maxOffset)
                            let angle = atan2(rawY, rawX)
                            let knobX = clamped * cos(angle)
                            let knobY = clamped * sin(angle)
                            state = CGSize(width: knobX, height: knobY)
                            let normalizedX = knobX / maxOffset
                            let normalizedY = -knobY / maxOffset
                            appState.updateJoystickDirection(CGPoint(x: normalizedX, y: normalizedY))
                        }
                        .onEnded { _ in
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) {
                                knobPosition = .zero
                            }
                            appState.updateJoystickDirection(.zero)
                        }
                )
        }
        .frame(width: 132, height: 132)
        .focusable()
        .background(WindowAccessor { window in joystickWindow = window })
        .onAppear { installKeyMonitor() }
        .onDisappear { removeKeyMonitor() }
    }

    /// Everything the router needs from the live event, read at monitor time (F-15.4).
    private func keyContext(for event: NSEvent) -> JoystickKeyContext {
        let window = event.window
        let responder = window?.firstResponder
        return JoystickKeyContext(
            settingsPanelShown: appState.isSettingsPanelShown,
            firstResponderIsTextInput: responder.map(Self.isTextInputResponder) ?? false,
            hasModifierKeys: !event.modifierFlags
                .intersection([.command, .option, .shift, .control]).isEmpty,
            isJoystickWindow: window != nil && window === joystickWindow
        )
    }

    /// The field editor (an NSTextView), a text view, or a text field: any of them owns
    /// the arrow keys for caret movement and selection, so the monitor must not steal them.
    private static func isTextInputResponder(_ responder: NSResponder) -> Bool {
        responder is NSText || responder is NSTextView || responder is NSTextField
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            switch keyRouter.handle(
                keyCode: event.keyCode,
                isKeyDown: event.type == .keyDown,
                context: keyContext(for: event)
            ) {
            case .passThrough:
                return event
            case .steer(let direction):
                // updateJoystickDirection engages the joystick when it is not running;
                // a second start here raced it (and repeated on key-repeat).
                appState.updateJoystickDirection(direction)
                return nil
            case .release:
                appState.updateJoystickDirection(.zero)
                return nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

/// Reports the NSWindow a view lives in, so the joystick's key monitor can tell its own
/// window apart from sheets, the Settings window and dialogs (F-15.4).
private struct WindowAccessor: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onChange(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onChange(nsView.window) }
    }
}

#if DEBUG
struct JoystickControlView_Previews: PreviewProvider {
    static var previews: some View {
        ZStack {
            Organic.neutral200
            JoystickControlView()
                .environmentObject(AppState())
        }
        .frame(width: 200, height: 200)
    }
}
#endif
