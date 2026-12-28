import AppKit
import SwiftUI

// Overrides exist only inside the gallery/render fixtures. Real controls derive their state from SwiftUI.
enum MeetControlState: String, CaseIterable { case normal, hover, pressed, focus, focusHover, disabled, active, open, selected }
private struct PreviewStateKey: EnvironmentKey { static let defaultValue: MeetControlState? = nil }
private struct NativeControlsKey: EnvironmentKey { static let defaultValue = true }
private struct SearchPresentedKey: EnvironmentKey { static let defaultValue = false }
private struct SurfaceKey: EnvironmentKey { static let defaultValue: MeetColor = .bgMain }
private struct ModalPresentedKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False inside a window that is leaving (`MeetModal`): it keeps no keys, shortcuts or focus.
    var meetModalPresented: Bool { get { self[ModalPresentedKey.self] } set { self[ModalPresentedKey.self] = newValue } }
    var meetSearchPresented: Bool { get { self[SearchPresentedKey.self] } set { self[SearchPresentedKey.self] = newValue } }
    var meetNativeControls: Bool { get { self[NativeControlsKey.self] } set { self[NativeControlsKey.self] = newValue } }
    var meetPreviewState: MeetControlState? {
        get { self[PreviewStateKey.self] } set { self[PreviewStateKey.self] = newValue }
    }
    var meetSurface: MeetColor { get { self[SurfaceKey.self] } set { self[SurfaceKey.self] = newValue } }
}
struct MeetHover: ViewModifier {
    @Binding var hovering: Bool
    /// Hover-in is instant so a pointer sweep never lags; hover-out fades (MeetMotion.hoverOut).
    /// A colour fade is not motion, so Reduce Motion keeps it.
    func body(content: Content) -> some View {
        content.onHover { inside in
            if inside { hovering = true } else { withAnimation(MeetMotion.hoverOut) { hovering = false } }
        }
    }
}
struct MeetFocusRing: ViewModifier {
    let visible: Bool
    let radius: CGFloat
    @Environment(\.meetSurface) private var surface
    func body(content: Content) -> some View {
        content.overlay {
            if visible {
                RoundedRectangle(cornerRadius: radius + MeetBorder.thick)
                    .stroke(surface.color, lineWidth: MeetBorder.thick)
                    .padding(-MeetBorder.thick / 2)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius + MeetBorder.thick + MeetBorder.focus / 2)
                            .stroke(MeetColor.focusRing.color, lineWidth: MeetBorder.focus)
                            .padding(-MeetBorder.thick - MeetBorder.focus / 2)
                    }.allowsHitTesting(false)
            }
        }
    }
}
extension View {
    func meetHover(_ value: Binding<Bool>) -> some View { modifier(MeetHover(hovering: value)) }
    func meetFocus(_ focused: Bool, radius: CGFloat = MeetRadius.full) -> some View {
        modifier(MeetFocusRing(visible: focused, radius: radius))
    }
}

/// A one-shot arrival for content that appears on its own (an error after a failed save):
/// fades in and settles 4 pt into place (MeetMotion.arrive). Give the content a new `id`
/// to replay it for a new message. Reduce Motion keeps the fade.
struct MeetArrive: ViewModifier {
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.meetPreviewState) private var preview
    func body(content: Content) -> some View {
        let visible = shown || preview != nil
        content
            .animation(MeetMotion.arrive) { $0
                .opacity(visible ? 1 : 0)
                .offset(y: visible || reduceMotion ? 0 : MeetMotion.arriveOffset) }
            .onAppear { shown = true }
    }
}
extension View {
    func meetArrive() -> some View { modifier(MeetArrive()) }
}

/// Shared presentation for windows over a scrim (dialogs, sheets, the promise window) that come and
/// goes. The window and its scrim fade in together (MeetMotion.arrive) and leave faster
/// (MeetMotion.fast); opacity only, so Reduce Motion keeps it. A window open on the first show
/// stands at once, and a new item in an open window does not fade it. A leaving window keeps
/// its last item on screen but takes no clicks, keys, shortcuts, focus or VoiceOver, and its
/// `MeetDialogHost` leaves `MeetOpenDialogs` at once; opening it again brings it back.
struct MeetModal<Item, Content: View>: View {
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
                    .environment(\.meetModalPresented, present)
                    .allowsHitTesting(present)
                    .accessibilityHidden(!present)
                    .animation(visible ? MeetMotion.arrive : .easeOut(duration: MeetMotion.fast)) { $0.opacity(visible ? 1 : 0) }
            }
        }
        // `initial` fades in a window mounted with its item (`fadesInOnFirstShow`).
        .onChange(of: present, initial: true) { was, present in
            guard present || was else { return }
            leaving = !present
            guard !present else { visible = true; return }
            withAnimation(.easeOut(duration: MeetMotion.fast)) { visible = false } completion: { if !visible { leaving = false } }
        }
    }

    @MainActor private final class Kept { var item: Item? }
}

/// The scrim under every modal, covering the whole window. A click on it, the top bar
/// included, does `action`. A button, not a tap: over the titlebar band (the top safe area)
/// SwiftUI gives clicks only to controls, so a tap let the page's top bar answer under the window.
/// Dismiss only on a stationary click. When Meet or the pointer moved between press and release (Meet dragged
/// by its top), nothing happens.
struct MeetScrim: View {
    let action: () -> Void
    @State private var press = Press()
    var body: some View {
        Button { if press.stayed() { action() } } label: { MeetColor.overlayScrim.color.contentShape(Rectangle()) }
            .buttonStyle(Style()).focusable(false).ignoresSafeArea().accessibilityHidden(true)
            .onAppear { press.watch() }.onDisappear { press.stop() }
    }
    /// No pressed look: the scrim stays as it is until the window leaves.
    private struct Style: ButtonStyle { func makeBody(configuration: Configuration) -> some View { configuration.label } }

    /// The last press and release: where Meet stood and where the pointer was in it.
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
        /// Meet still where it stood at the press, and the release on the press point.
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
    /// A window's keyboard shortcut; a leaving window (`MeetModal`) drops it, so the key reaches the page.
    func meetModalShortcut(_ shortcut: KeyboardShortcut?) -> some View { modifier(MeetModalKeys(shortcut: shortcut)) }
    /// A window's Esc; a leaving window (`MeetModal`) drops it.
    func meetModalExit(_ action: @escaping () -> Void) -> some View { modifier(MeetModalKeys(exit: action)) }
}
private struct MeetModalKeys: ViewModifier {
    var shortcut: KeyboardShortcut?
    var exit: (() -> Void)?
    @Environment(\.meetModalPresented) private var presented
    func body(content: Content) -> some View {
        if let exit {
            content.onExitCommand(perform: presented ? exit : nil)
        } else {
            content.keyboardShortcut(presented ? shortcut : nil)
        }
    }
}

/// Captures the exact window click point that opened a `MeetEditTrigger`, so
/// `MeetInPlaceTextView` places the caret where the click landed even if the pointer
/// moves before focus arrives, while keyboard/menu/VoiceOver starts place it at the end.
@MainActor enum MeetEditClickPoint {
    private struct Entry {
        let windowNumber: Int
        let locationInWindow: NSPoint
        let timestamp: TimeInterval
    }
    private static var installed = false
    private static var activeMouseClick: Entry?
    private static var pending: Entry?

    static func ensureInstalled() {
        guard !installed else { return }
        installed = true
        _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown]) { event in
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                if let window = event.window {
                    activeMouseClick = Entry(windowNumber: window.windowNumber,
                                             locationInWindow: event.locationInWindow,
                                             timestamp: ProcessInfo.processInfo.systemUptime)
                }
            case .keyDown:
                activeMouseClick = nil
                pending = nil
            default: break
            }
            return event
        }
    }

    static func promoteActiveClick(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let click = activeMouseClick, now - click.timestamp < 0.25 {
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
                        now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> NSPoint? {
        guard let entry = pending else { return nil }
        pending = nil
        guard entry.windowNumber == window.windowNumber, now - entry.timestamp < 0.5 else { return nil }
        return entry.locationInWindow
    }
}

/// Text that turns into a field on click is a real control too. Tab
/// (Full Keyboard Access) reaches it, Space or Return starts editing, VoiceOver reads a
/// button with the named action. Inline edit stays Linear's: no box, only the focus ring.
struct MeetEditTrigger: ViewModifier {
    let name: String
    var enabled = true
    let action: () -> Void
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        if enabled {
            let _ = MeetEditClickPoint.ensureInstalled()
            Button(action: triggerFromButton) { content.contentShape(Rectangle()) }.buttonStyle(.plain)
                .pointerStyle(.horizontalText)
                .focused($focused).meetFocus(focused, radius: MeetRadius.item)
                .onKeyPress(.return) { MeetEditClickPoint.clear(); action(); return .handled }
                .accessibilityAction(named: name) { MeetEditClickPoint.clear(); action() }
        } else {
            content
        }
    }
    private func triggerFromButton() {
        MeetEditClickPoint.promoteActiveClick()
        action()
    }
}
extension View {
    /// Click, Tab then Space or Return, or VoiceOver `name` starts editing.
    func meetEditTrigger(_ name: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        modifier(MeetEditTrigger(name: name, enabled: enabled, action: action))
    }
}

/// A list whose rows the owner removes or regroups. Screens call these instead of
/// animating themselves (the screen motion guard): rows slide to their new places and a
/// leaving or arriving row fades. Reduce Motion: no slide, the change is instant.
struct MeetListChanges<Value: Equatable, Instant: Hashable>: ViewModifier {
    let value: Value
    let instant: Instant
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? nil : MeetMotion.listChange, value: value)
            .id(instant)
    }
}
extension View {
    /// On the list container, keyed by the rows' ids in order.
    func meetListChanges<Value: Equatable>(_ value: Value) -> some View {
        modifier(MeetListChanges(value: value, instant: 0))
    }
    /// On a list whose filter or sort (`instant`) jumps without animating row moves.
    func meetListChanges<Value: Equatable, Instant: Hashable>(_ value: Value, instant: Instant) -> some View {
        modifier(MeetListChanges(value: value, instant: instant))
    }
    /// On each row: fades in and out when the list changes.
    func meetListRow() -> some View { transition(.opacity) }
}

/// The app sidebar's slide. One clock moves the AppKit column (`onFrame`) and everything
/// SwiftUI places beside it (`meetSidebarPadding`, `meetSidebarOffset`) on MeetMotion's sidebar
/// duration and curve, so they start, turn back and stop together. No SwiftUI transaction carries
/// it: the split columns are separate hosting controllers, and nothing else on a page animates
/// with it. A move that is not animated (navigation, Reduce Motion) lands at once.
@MainActor @Observable final class MeetSidebarMotion {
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
        let time = min(1, max(0, (now() - began) / MeetMotion.sidebarDuration))
        guard time < 1 else { stop(); show(target); return }
        show(start.value + (target - start.value) * MeetMotion.sidebarCurve.value(at: time))
    }
    private func show(_ value: CGFloat) {
        guard value != progress else { return }
        progress = value
        onFrame(value)
    }
    private func stop() { timer?.invalidate(); timer = nil; start = nil }
}
private struct SidebarMotionKey: EnvironmentKey { static let defaultValue: MeetSidebarMotion? = nil }
extension EnvironmentValues {
    var meetSidebarMotion: MeetSidebarMotion? {
        get { self[SidebarMotionKey.self] } set { self[SidebarMotionKey.self] = newValue }
    }
}
/// Reads the slide in its own body: a frame re-renders this modifier, not the page under it.
private struct MeetSidebarFollow: ViewModifier {
    enum Kind { case padding(shown: CGFloat, hidden: CGFloat), offset(CGFloat) }
    let kind: Kind
    let collapsed: Bool
    var follows = true
    @Environment(\.meetSidebarMotion) private var motion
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
    func meetSidebarPadding(shown: CGFloat, hidden: CGFloat, collapsed: Bool, follows: Bool = true) -> some View {
        modifier(MeetSidebarFollow(kind: .padding(shown: shown, hidden: hidden), collapsed: collapsed, follows: follows))
    }
    /// Content laid out at its place for `collapsed` starts the slide from its other place,
    /// `travel` points away (hidden minus shown), and arrives with the sidebar.
    func meetSidebarOffset(_ travel: CGFloat, collapsed: Bool) -> some View {
        modifier(MeetSidebarFollow(kind: .offset(travel), collapsed: collapsed))
    }
}

/// Receives unhandled `keyDown` events from the enclosing hosting view's responder chain
/// so shortcuts resolve physical keys independent of the active keyboard layout.
struct MeetKeyDownBridge: NSViewRepresentable {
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
struct MeetCaughtUp: ViewModifier {
    let play: Bool
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let visible = shown || !play
        content
            .animation(play ? MeetMotion.caughtUp : nil) { $0
                .opacity(visible ? 1 : 0)
                .offset(y: visible || reduceMotion ? 0 : MeetMotion.caughtUpRise) }
            .onAppear { shown = true }
    }
}
extension View {
    func meetCaughtUp(_ play: Bool) -> some View { modifier(MeetCaughtUp(play: play)) }
}
