import AppKit
import SwiftUI

// Overrides exist only inside the gallery/render fixtures. Real controls derive their state from SwiftUI.
enum DSControlState: String, CaseIterable { case normal, hover, pressed, focus, focusHover, disabled, active, open, selected }
private struct PreviewStateKey: EnvironmentKey { static let defaultValue: DSControlState? = nil }
private struct NativeControlsKey: EnvironmentKey { static let defaultValue = true }
private struct SearchPresentedKey: EnvironmentKey { static let defaultValue = false }
private struct SurfaceKey: EnvironmentKey { static let defaultValue: DSColor = .bgMain }
private struct ModalPresentedKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False inside a window that is leaving (`DSModal`): it keeps no keys, shortcuts or focus.
    var dsModalPresented: Bool { get { self[ModalPresentedKey.self] } set { self[ModalPresentedKey.self] = newValue } }
    var dsSearchPresented: Bool { get { self[SearchPresentedKey.self] } set { self[SearchPresentedKey.self] = newValue } }
    var dsNativeControls: Bool { get { self[NativeControlsKey.self] } set { self[NativeControlsKey.self] = newValue } }
    var dsPreviewState: DSControlState? {
        get { self[PreviewStateKey.self] } set { self[PreviewStateKey.self] = newValue }
    }
    var dsSurface: DSColor { get { self[SurfaceKey.self] } set { self[SurfaceKey.self] = newValue } }
}
struct DSHover: ViewModifier {
    @Binding var hovering: Bool
    /// Hover-in is instant so a pointer sweep never lags; hover-out fades (DSMotion.hoverOut).
    /// A colour fade is not motion, so Reduce Motion keeps it.
    func body(content: Content) -> some View {
        content.onHover { inside in
            if inside { hovering = true } else { withAnimation(DSMotion.hoverOut) { hovering = false } }
        }
    }
}
struct DSFocusRing: ViewModifier {
    let visible: Bool
    let radius: CGFloat
    @Environment(\.dsSurface) private var surface
    func body(content: Content) -> some View {
        content.overlay {
            if visible {
                RoundedRectangle(cornerRadius: radius + DSBorder.thick)
                    .stroke(surface.color, lineWidth: DSBorder.thick)
                    .padding(-DSBorder.thick / 2)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius + DSBorder.thick + DSBorder.focus / 2)
                            .stroke(DSColor.focusRing.color, lineWidth: DSBorder.focus)
                            .padding(-DSBorder.thick - DSBorder.focus / 2)
                    }.allowsHitTesting(false)
            }
        }
    }
}
extension View {
    func dsHover(_ value: Binding<Bool>) -> some View { modifier(DSHover(hovering: value)) }
    func dsFocus(_ focused: Bool, radius: CGFloat = DSRadius.full) -> some View {
        modifier(DSFocusRing(visible: focused, radius: radius))
    }
}

/// A one-shot arrival for content that appears on its own (an error after a failed save):
/// fades in and settles 4 pt into place (DSMotion.arrive). Give the content a new `id`
/// to replay it for a new message. Reduce Motion keeps the fade.
struct DSArrive: ViewModifier {
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dsPreviewState) private var preview
    func body(content: Content) -> some View {
        let visible = shown || preview != nil
        content
            .animation(DSMotion.arrive) { $0
                .opacity(visible ? 1 : 0)
                .offset(y: visible || reduceMotion ? 0 : DSMotion.arriveOffset) }
            .onAppear { shown = true }
    }
}
extension View {
    func dsArrive() -> some View { modifier(DSArrive()) }
}

/// Shared presentation for windows over a scrim (dialogs, sheets, the promise window) that come and
/// goes. The window and its scrim fade in together (DSMotion.arrive) and leave faster
/// (DSMotion.fast); opacity only, so Reduce Motion keeps it. A window open on the first show
/// stands at once, and a new item in an open window does not fade it. A leaving window keeps
/// its last item on screen but takes no clicks, keys, shortcuts, focus or VoiceOver, and its
/// `DSDialogHost` leaves `DSOpenDialogs` at once; opening it again brings it back.
struct DSModal<Item, Content: View>: View {
    private let item: Item?
    private let content: (Item) -> Content
    @State private var visible: Bool
    @State private var leaving = false
    @State private var kept = Kept()

    /// `fadesInOnFirstShow`: a window mounted only to show the item (the quit question's panel).
    init(_ item: Item?, fadesInOnFirstShow: Bool = false, @ViewBuilder content: @escaping (Item) -> Content) {
        self.item = item
        self.content = content
        _visible = State(initialValue: item != nil && !fadesInOnFirstShow)
    }

    var body: some View {
        let present = item != nil
        // The item a leaving window keeps showing; read `leaving` so its end re-renders.
        let _ = { if let item { kept.item = item } else if !leaving, visible == present { kept.item = nil } }()
        ZStack {
            if let shown = item ?? kept.item {
                content(shown)
                    .environment(\.dsModalPresented, present)
                    .allowsHitTesting(present)
                    .accessibilityHidden(!present)
                    .animation(visible ? DSMotion.arrive : .easeOut(duration: DSMotion.fast)) { $0.opacity(visible ? 1 : 0) }
            }
        }
        // `initial` fades in a window mounted with its item (`fadesInOnFirstShow`).
        .onChange(of: present, initial: true) { was, present in
            guard present || was else { return }
            leaving = !present
            guard !present else { visible = true; return }
            withAnimation(.easeOut(duration: DSMotion.fast)) { visible = false } completion: { if !visible { leaving = false } }
        }
    }

    @MainActor private final class Kept { var item: Item? }
}

/// The scrim under every modal, covering the whole window. A click on it, the top bar
/// included, does `action`. A button, not a tap: over the titlebar band (the top safe area)
/// SwiftUI gives clicks only to controls, so a tap let the page's top bar answer under the window.
/// Dismiss only on a stationary click. When Since or the pointer moved between press and release (Since dragged
/// by its top), nothing happens.
struct DSScrim: View {
    let action: () -> Void
    @State private var press = Press()
    var body: some View {
        Button { if press.stayed() { action() } } label: { DSColor.overlayScrim.color.contentShape(Rectangle()) }
            .buttonStyle(Style()).focusable(false).ignoresSafeArea().accessibilityHidden(true)
            .onAppear { press.watch() }.onDisappear { press.stop() }
    }
    /// No pressed look: the scrim stays as it is until the window leaves.
    private struct Style: ButtonStyle { func makeBody(configuration: Configuration) -> some View { configuration.label } }

    /// The last press and release: where Since stood and where the pointer was in it.
    @MainActor private final class Press {
        private var monitor: Any?
        private weak var window: NSWindow?
        private var origin: NSPoint?, down: NSPoint?, up: NSPoint?
        func watch() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                if event.type == .leftMouseDown {
                    self.window = event.window
                    self.origin = event.window?.frame.origin
                    self.down = event.locationInWindow
                    self.up = nil
                } else {
                    self.up = event.locationInWindow
                }
                return event
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        /// Since still where it stood at the press, and the release on the press point.
        func stayed() -> Bool {
            defer { origin = nil; down = nil; up = nil }
            if let origin, let window, window.frame.origin != origin { return false }
            guard let down, let up else { return true }
            return hypot(up.x - down.x, up.y - down.y) <= Self.slop
        }
        /// A click's own wobble on a trackpad.
        private static let slop: CGFloat = 2
    }
}

extension View {
    /// A window's keyboard shortcut; a leaving window (`DSModal`) drops it, so the key reaches the page.
    func dsModalShortcut(_ shortcut: KeyboardShortcut?) -> some View { modifier(DSModalKeys(shortcut: shortcut)) }
    /// A window's Esc; a leaving window (`DSModal`) drops it.
    func dsModalExit(_ action: @escaping () -> Void) -> some View { modifier(DSModalKeys(exit: action)) }
}
private struct DSModalKeys: ViewModifier {
    var shortcut: KeyboardShortcut?
    var exit: (() -> Void)?
    @Environment(\.dsModalPresented) private var presented
    func body(content: Content) -> some View {
        if let exit {
            content.onExitCommand(perform: presented ? exit : nil)
        } else {
            content.keyboardShortcut(presented ? shortcut : nil)
        }
    }
}

/// Captures the exact window click point that opened a `DSEditTrigger`, so
/// `DSInPlaceTextView` places the caret where the click landed even if the pointer
/// moves before focus arrives, while keyboard/menu/VoiceOver starts place it at the end.
@MainActor enum DSEditClickPoint {
    private struct Entry {
        let windowNumber: Int
        let locationInWindow: NSPoint
        let timestamp: TimeInterval
    }
    private static var installed = false
    private static var activeMouseClick: Entry?
    private static var pending: Entry?
    static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    static func ensureInstalled() {
        guard !installed else { return }
        installed = true
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown]) { event in
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                if let window = event.window {
                    activeMouseClick = Entry(windowNumber: window.windowNumber,
                                             locationInWindow: event.locationInWindow,
                                             timestamp: now())
                }
            case .keyDown:
                activeMouseClick = nil
                pending = nil
            default: break
            }
            return event
        }
    }

    static func promoteActiveClick(now: TimeInterval? = nil) {
        let current = now ?? Self.now()
        if let click = activeMouseClick, current - click.timestamp < 0.25 {
            pending = click
        } else {
            pending = nil
        }
        activeMouseClick = nil
    }

    static func clear() {
        activeMouseClick = nil
        pending = nil
    }

    static func consume(for window: NSWindow,
                        now: TimeInterval? = nil) -> NSPoint? {
        guard let entry = pending else { return nil }
        pending = nil
        let current = now ?? Self.now()
        guard entry.windowNumber == window.windowNumber, current - entry.timestamp < 0.5 else { return nil }
        return entry.locationInWindow
    }
}

/// Text that turns into a field on click is a real control too. Tab
/// (Full Keyboard Access) reaches it, Space or Return starts editing, VoiceOver reads a
/// button with the named action. Inline edit stays Linear's: no box, only the focus ring.
struct DSEditTrigger: ViewModifier {
    let name: String
    var enabled = true
    let action: () -> Void
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        if enabled {
            let _ = DSEditClickPoint.ensureInstalled()
            Button(action: triggerFromButton) { content.contentShape(Rectangle()) }.buttonStyle(.plain)
                .pointerStyle(.horizontalText)
                .focused($focused).dsFocus(focused, radius: DSRadius.item)
                .onKeyPress(.return) { DSEditClickPoint.clear(); action(); return .handled }
                .accessibilityAction(named: name) { DSEditClickPoint.clear(); action() }
        } else {
            content
        }
    }
    private func triggerFromButton() {
        DSEditClickPoint.promoteActiveClick()
        action()
    }
}
extension View {
    /// Click, Tab then Space or Return, or VoiceOver `name` starts editing.
    func dsEditTrigger(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        modifier(DSEditTrigger(name: name, enabled: enabled, action: action))
    }
}

/// A list whose rows the owner removes or regroups. Screens call these instead of
/// animating themselves (the screen motion guard): rows slide to their new places and a
/// leaving or arriving row fades. Reduce Motion: no slide, the change is instant.
struct DSListChanges<Value: Equatable, Instant: Hashable>: ViewModifier {
    let value: Value
    let instant: Instant
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? nil : DSMotion.listChange, value: value)
            .id(instant)
    }
}
extension View {
    /// On the list container, keyed by the rows' ids in order.
    func dsListChanges<Value: Equatable>(_ value: Value) -> some View {
        modifier(DSListChanges(value: value, instant: 0))
    }
    /// On a list whose filter or sort (`instant`) jumps without animating row moves.
    func dsListChanges<Value: Equatable, Instant: Hashable>(_ value: Value, instant: Instant) -> some View {
        modifier(DSListChanges(value: value, instant: instant))
    }
    /// On each row: fades in and out when the list changes.
    func dsListRow() -> some View { transition(.opacity) }
}

/// The app sidebar's slide. One clock moves the AppKit column (`onFrame`) and everything
/// SwiftUI places beside it (`dsSidebarPadding`, `dsSidebarOffset`) on DSMotion's sidebar
/// duration and curve, so they start, turn back and stop together. No SwiftUI transaction carries
/// it: the split columns are separate hosting controllers, and nothing else on a page animates
/// with it. A move that is not animated (navigation, Reduce Motion) lands at once.
@MainActor @Observable final class DSSidebarMotion {
    /// 0 with the sidebar shown, 1 hidden.
    private(set) var progress: CGFloat
    @ObservationIgnored var onFrame: (CGFloat) -> Void = { _ in }
    @ObservationIgnored private var target: CGFloat
    /// Where the slide starts; its time is stamped at the first frame, after the click's update.
    @ObservationIgnored private var start: (value: CGFloat, time: TimeInterval?)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let now: () -> TimeInterval

    init(collapsed: Bool, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        let value: CGFloat = collapsed ? 1 : 0
        progress = value
        target = value
        self.now = now
    }
    /// A second click mid-slide turns back from where the sidebar is.
    func move(collapsed: Bool, animated: Bool) {
        let next: CGFloat = collapsed ? 1 : 0
        guard animated else { stop(); target = next; show(next); return }
        guard next != target else { return }
        target = next
        start = (progress, nil)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    /// One frame; the timer calls it, tests call it with their own clock.
    func tick() {
        guard let start else { return }
        guard let began = start.time else { self.start = (start.value, now()); return }
        let time = min(1, max(0, (now() - began) / DSMotion.sidebarDuration))
        guard time < 1 else { stop(); show(target); return }
        show(start.value + (target - start.value) * DSMotion.sidebarCurve.value(at: time))
    }
    private func show(_ value: CGFloat) {
        guard value != progress else { return }
        progress = value
        onFrame(value)
    }
    private func stop() { timer?.invalidate(); timer = nil; start = nil }
}
private struct SidebarMotionKey: EnvironmentKey { static let defaultValue: DSSidebarMotion? = nil }
extension EnvironmentValues {
    var dsSidebarMotion: DSSidebarMotion? {
        get { self[SidebarMotionKey.self] } set { self[SidebarMotionKey.self] = newValue }
    }
}
/// Reads the slide in its own body: a frame re-renders this modifier, not the page under it.
private struct DSSidebarFollow: ViewModifier {
    enum Kind { case padding(shown: CGFloat, hidden: CGFloat), offset(CGFloat) }
    let kind: Kind
    let collapsed: Bool
    var follows = true
    @Environment(\.dsSidebarMotion) private var motion
    @ViewBuilder func body(content: Content) -> some View {
        let progress = (follows ? motion?.progress : nil) ?? (collapsed ? 1 : 0)
        switch kind {
        case let .padding(shown, hidden): content.padding(.leading, shown + (hidden - shown) * progress)
        case let .offset(travel): content.offset(x: travel * (progress - (collapsed ? 1 : 0)))
        }
    }
}
extension View {
    /// A leading inset beside the app sidebar: `shown` with it, `hidden` without, and in between
    /// along its slide. Off the sidebar's edge (`follows` false) it keeps the place for `collapsed`.
    func dsSidebarPadding(shown: CGFloat, hidden: CGFloat, collapsed: Bool, follows: Bool = true) -> some View {
        modifier(DSSidebarFollow(kind: .padding(shown: shown, hidden: hidden), collapsed: collapsed, follows: follows))
    }
    /// Content laid out at its place for `collapsed` starts the slide from its other place,
    /// `travel` points away (hidden minus shown), and arrives with the sidebar.
    func dsSidebarOffset(_ travel: CGFloat, collapsed: Bool) -> some View {
        modifier(DSSidebarFollow(kind: .offset(travel), collapsed: collapsed))
    }
}

/// Receives unhandled `keyDown` events from the enclosing hosting view's responder chain
/// so shortcuts resolve physical keys independent of the active keyboard layout.
struct DSKeyDownBridge: NSViewRepresentable {
    let enabled: Bool
    let handle: (NSEvent) -> Bool
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.enabled = enabled; view.handle = handle; view.attach()
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: NSView {
        var enabled = false
        var handle: (NSEvent) -> Bool = { _ in false }
        private weak var chainNode: NSResponder?
        private lazy var responder = Responder(owner: self)

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        func attach() {
            guard let target = enclosingHost() else { detach(); return }
            // NSView.nextResponder forwards writes to its NSViewController; splice after the controller.
            let anchor: NSResponder = (target.nextResponder as? NSViewController) ?? target
            if chainNode === anchor, let next = anchor.nextResponder,
               sequence(first: next, next: \.nextResponder).contains(where: { $0 === responder }) { return }
            detach()
            chainNode = anchor
            responder.nextResponder = anchor.nextResponder
            anchor.nextResponder = responder
        }
        func detach() {
            if let chainNode, let prev = sequence(first: chainNode, next: \.nextResponder).first(where: { $0.nextResponder === responder }) {
                prev.nextResponder = responder.nextResponder
            }
            responder.nextResponder = nil; chainNode = nil
        }
        private func enclosingHost() -> NSView? {
            guard let start = superview else { return window?.contentView }
            return sequence(first: start, next: \.superview).first { String(describing: type(of: $0)).contains("NSHostingView") } ?? window?.contentView
        }
        private final class Responder: NSResponder {
            weak var owner: Anchor?
            init(owner: Anchor) { self.owner = owner; super.init() }
            required init?(coder: NSCoder) { nil }
            override func keyDown(with event: NSEvent) {
                if let owner, owner.enabled, !(event.window?.firstResponder is NSText), owner.handle(event) { return }
                nextResponder?.keyDown(with: event)
            }
        }
    }
}

/// Inbox zero arrival: rises 6 pt and fades in once, only when `play` (the owner just cleared
/// the Inbox), never on a visit to an Inbox that was already empty. Reduce Motion: fade only.
struct DSCaughtUp: ViewModifier {
    let play: Bool
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let visible = shown || !play
        content
            .animation(play ? DSMotion.caughtUp : nil) { $0
                .opacity(visible ? 1 : 0)
                .offset(y: visible || reduceMotion ? 0 : DSMotion.caughtUpRise) }
            .onAppear { shown = true }
    }
}
extension View {
    func dsCaughtUp(_ play: Bool) -> some View { modifier(DSCaughtUp(play: play)) }
}
