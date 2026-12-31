import AppKit
import SwiftUI

private struct PopoverMaximumHeightKey: EnvironmentKey { static let defaultValue = CGFloat.greatestFiniteMagnitude }
extension EnvironmentValues {
    var meetPopoverMaximumHeight: CGFloat {
        get { self[PopoverMaximumHeightKey.self] }
        set { self[PopoverMaximumHeightKey.self] = newValue }
    }
}
enum MeetPopoverPlacement {
    static func surfaceOrigin(size: NSSize, trigger: NSRect, bounds: NSRect) -> NSPoint {
        var y = trigger.minY - MeetSpace.s050 - size.height
        if y < bounds.minY { y = trigger.maxY + MeetSpace.s050 }
        return NSPoint(x: min(max(trigger.minX, bounds.minX), max(bounds.minX, bounds.maxX - size.width)),
                       y: min(max(y, bounds.minY), max(bounds.minY, bounds.maxY - size.height)))
    }
}

enum MeetPopoverDismissal {
    static func shouldDismiss(click: NSPoint, popover: NSRect, trigger: NSRect) -> Bool {
        !popover.contains(click) && !trigger.contains(click)
    }
}

extension View {
    /// A separate transparent child window lets the surface escape sidebar/scroll clipping.
    /// MeetPopover supplies all visible chrome; AppKit adds neither an arrow nor a shadow.
    func meetPopover<Content: View>(isPresented: Binding<Bool>, alignment: HorizontalAlignment = .leading, gap: CGFloat = MeetSpace.s050, dismissalTrigger: NSView? = nil, constrainToWindow: Bool = false, onCancel: (() -> Void)? = nil, @ViewBuilder content: () -> Content) -> some View {
        background(MeetPopoverAnchor(isPresented: isPresented, alignment: alignment, gap: gap, dismissalTrigger: dismissalTrigger,
            content: isPresented.wrappedValue ? content() : nil,
            constrainToWindow: constrainToWindow, onCancel: onCancel).allowsHitTesting(false))
    }
}

private struct MeetPopoverAnchor<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var alignment: HorizontalAlignment
    var gap: CGFloat
    var dismissalTrigger: NSView?
    let content: Content?
    let constrainToWindow: Bool
    var onCancel: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    func makeCoordinator() -> MeetPopoverPresenter { MeetPopoverPresenter() }
    func makeNSView(context: Context) -> MeetPopoverAnchorView {
        let view = MeetPopoverAnchorView()
        view.windowChanged = { [weak presenter = context.coordinator, weak view] in
            guard let view else { return }
            presenter?.windowChanged(anchor: view)
        }
        return view
    }
    func updateNSView(_ view: MeetPopoverAnchorView, context: Context) {
        context.coordinator.update(anchor: view, isPresented: $isPresented,
            content: content.map { AnyView($0.environment(\.colorScheme, colorScheme)) } ?? AnyView(EmptyView()),
            alignment: alignment, gap: gap, dismissalTrigger: dismissalTrigger, constrainToWindow: constrainToWindow,
            onCancel: onCancel)
    }
    static func dismantleNSView(_ view: MeetPopoverAnchorView, coordinator: MeetPopoverPresenter) {
        view.windowChanged = nil
        coordinator.close()
    }
}

private final class MeetPopoverAnchorView: NSView {
    var windowChanged: (() -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); windowChanged?() }
}

@MainActor protocol MeetPopoverKeyHandler: AnyObject {
    func performKeyEquivalent(with event: NSEvent) -> Bool
    func handleKeyDown(_ event: NSEvent) -> Bool
}
extension MeetPopoverKeyHandler {
    func performKeyEquivalent(with event: NSEvent) -> Bool { false }
}

/// Installs a shared key handler on the enclosing `MeetPopoverPanel`.
struct MeetPopoverKeyBridge: NSViewRepresentable {
    let handler: any MeetPopoverKeyHandler
    var onUpdate: (() -> Void)? = nil
    var onAttach: ((MeetPopoverPanel?) -> Void)? = nil
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        onUpdate?()
        view.handler = handler
        view.onAttach = onAttach
        view.attach()
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach() }
    final class Anchor: NSView {
        weak var handler: (any MeetPopoverKeyHandler)?
        var onAttach: ((MeetPopoverPanel?) -> Void)?
        private weak var panel: MeetPopoverPanel?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        func attach() {
            let next = window as? MeetPopoverPanel
            if panel !== next { detach(); panel = next }
            panel?.keyHandler = handler
            onAttach?(panel)
        }
        func detach() {
            if panel?.keyHandler === handler { panel?.keyHandler = nil }
            panel = nil
            onAttach?(nil)
        }
    }
}

final class MeetPopoverPanel: NSPanel {
    weak var keyHandler: (any MeetPopoverKeyHandler)?
    weak var presenter: MeetPopoverPresenter?
    var menuController: MeetGlassMenuController? {
        get { keyHandler as? MeetGlassMenuController }
        set { keyHandler = newValue }
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyHandler?.performKeyEquivalent(with: event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKeyDown(event) { return }
        super.sendEvent(event)
    }
    func markedTextResponder(for event: NSEvent) -> NSResponder? {
        [event.window?.firstResponder, firstResponder].compactMap { $0 }
            .first { ($0 as? NSTextInputClient)?.hasMarkedText() == true }
    }
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, markedTextResponder(for: event) != nil,
           [53, 125, 126, 36, 76].contains(event.keyCode) {
            return false
        }
        return keyHandler?.handleKeyDown(event) == true
    }
    func dismissPopover() {
        if let presenter { presenter.cancelAndDismiss() } else { close() }
    }
    init(nonactivating: Bool = false) {
        super.init(contentRect: .zero, styleMask: nonactivating ? [.borderless, .nonactivatingPanel] : [.borderless],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = !nonactivating
        setAccessibilityRole(.popover)
    }
}

/// Reports SwiftUI size changes so the panel resizes only when its content's size changes.
final class MeetPopoverHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        window?.styleMask.contains(.nonactivatingPanel) == true || super.acceptsFirstMouse(for: event)
    }
    var sizeInvalidated: (() -> Void)?
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        sizeInvalidated?()
    }
}

/// The popovers open now. A popover opened from inside another one (its anchor
/// sits in that one's panel) keeps it; every other open popover closes.
@MainActor enum MeetOpenPopovers {
    private final class Entry { weak var presenter: MeetPopoverPresenter?; init(_ presenter: MeetPopoverPresenter) { self.presenter = presenter } }
    private static var entries: [Entry] = []
    static var open: [MeetPopoverPresenter] { entries.compactMap(\.presenter) }
    static func hasOpenPopover(in window: NSWindow? = nil) -> Bool {
        guard let window else { return !open.isEmpty }
        return open.contains { presenter in
            var current: NSWindow? = presenter.panel
            while let candidate = current {
                if candidate === window { return true }
                current = candidate.parent
            }
            return false
        }
    }
    static func opening(_ presenter: MeetPopoverPresenter, in parent: NSWindow) {
        var hosts = Set<ObjectIdentifier>()
        var window: NSWindow? = parent
        while let current = window { hosts.insert(ObjectIdentifier(current)); window = current.parent }
        for other in open where other !== presenter {
            if let panel = other.panel, hosts.contains(ObjectIdentifier(panel)) { continue }
            other.dismissAfterUpdate()
        }
        entries.removeAll { $0.presenter == nil || $0.presenter === presenter }
        entries.append(Entry(presenter))
        MeetOpenDialogs.notifyLayerChanged()
    }
    static func closed(_ presenter: MeetPopoverPresenter) {
        let before = entries.count
        entries.removeAll { $0.presenter == nil || $0.presenter === presenter }
        if entries.count != before { MeetOpenDialogs.notifyLayerChanged() }
    }
}

@MainActor final class MeetPopoverPresenter {
    private(set) var panel: MeetPopoverPanel?
    private var host: MeetPopoverHostingView?
    private weak var anchor: NSView?
    private var resizeScheduled = false
    private var placedSize = NSSize.zero
    /// Parent updates seen while open and how many of them resized the panel (tests).
    private(set) var contentUpdates = 0, panelResizes = 0
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var presented: Binding<Bool>?
    private var content = AnyView(EmptyView())
    private var triggerFrame = NSRect.zero
    private var constrainToWindow = false
    private var alignment: HorizontalAlignment = .leading
    /// Where the surface grows from: its corner nearest the trigger (set by `position`).
    private var popAnchor: UnitPoint = .topLeading
    private var gap: CGFloat = MeetSpace.s050
    private weak var dismissalTrigger: NSView?
    private var onCancel: (() -> Void)?

    func update(anchor: NSView, isPresented: Binding<Bool>, content: AnyView,
                alignment: HorizontalAlignment = .leading, gap: CGFloat = MeetSpace.s050, dismissalTrigger: NSView? = nil,
                constrainToWindow: Bool = false, onCancel: (() -> Void)? = nil) {
        guard isPresented.wrappedValue else { close(); return }
        self.alignment = alignment
        self.gap = gap
        self.dismissalTrigger = dismissalTrigger
        self.onCancel = onCancel
        presented = isPresented
        self.content = content
        self.constrainToWindow = constrainToWindow
        show(anchor: anchor)
    }
    func windowChanged(anchor: NSView) {
        if anchor.window == nil { dismiss() }
        else if presented?.wrappedValue == true { show(anchor: anchor) }
    }
    /// The parent view updates on every model change while a popover is open. Only the
    /// content is handed over then: assigning `contentView` and measuring `fittingSize`
    /// on each of those updates re-laid out the whole popover (and picker list) every time.
    private func show(anchor: NSView) {
        guard let parent = anchor.window else { return }
        self.anchor = anchor
        let inset = MeetLayout.shadowRadius + MeetLayout.shadowY
        let screen = parent.screen?.visibleFrame ?? parent.frame
        let bounds = parent.convertToScreen(parent.contentLayoutRect).intersection(screen).insetBy(dx: 4, dy: 4)
        let root = AnyView(content.environment(\.meetPopoverMaximumHeight,
            constrainToWindow ? max(0, bounds.height) : .greatestFiniteMagnitude)
            .modifier(MeetPopIn(anchor: popAnchor)).padding(inset))
        if let host, let window = panel, window.parent === parent {
            contentUpdates += 1
            host.rootView = root
            position(window, anchor: anchor, parent: parent)
            return
        }
        let host = self.host ?? MeetPopoverHostingView(rootView: root)
        host.rootView = root
        self.host = host
        let isNew = panel == nil
        let floating = parent.styleMask.contains(.nonactivatingPanel)
        let window = panel ?? MeetPopoverPanel(nonactivating: floating)
        if floating {
            window.level = parent.level
            window.collectionBehavior = parent.collectionBehavior
        }
        panel = window
        window.presenter = self
        window.contentView = host
        window.setContentSize(host.fittingSize)
        host.sizeInvalidated = { [weak self] in self?.scheduleResize() }
        position(window, anchor: anchor, parent: parent)
        if isNew {
            // Grow from the trigger's edge: the corner of the surface nearest the trigger.
            host.rootView = AnyView(content.environment(\.meetPopoverMaximumHeight,
                constrainToWindow ? max(0, bounds.height) : .greatestFiniteMagnitude)
                .modifier(MeetPopIn(anchor: popAnchor)).padding(inset))
            // One picker at a time. Opening one closes any other, except those it opens from.
            MeetOpenPopovers.opening(self, in: parent)
            parent.addChildWindow(window, ordered: .above)
            // The content pops in from the trigger (MeetPopIn); the panel itself shows at once.
            window.alphaValue = 1
            if floating { window.orderFrontRegardless() }
            else { window.makeKeyAndOrderFront(nil) }
            installDismissal(parent: parent)
        }
    }
    /// Coalesces size invalidations from one update into one measurement.
    private func scheduleResize() {
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resizeScheduled = false
                guard let host = self.host, let window = self.panel, let anchor = self.anchor, let parent = anchor.window else { return }
                // The host's size constraints may already have resized the panel; place it again either way.
                let size = host.fittingSize
                let before = window.frame.size
                if abs(size.width - host.frame.width) > 0.5 || abs(size.height - host.frame.height) > 0.5 { window.setContentSize(size) }
                if window.frame.size != before || window.frame.size != self.placedSize { self.panelResizes += 1 }
                self.position(window, anchor: anchor, parent: parent)
            }
        }
    }
    private func position(_ window: NSWindow, anchor: NSView, parent: NSWindow) {
        let inset = MeetLayout.shadowRadius + MeetLayout.shadowY
        let screen = parent.screen?.visibleFrame ?? parent.frame
        let bounds = parent.convertToScreen(parent.contentLayoutRect).intersection(screen).insetBy(dx: 4, dy: 4)
        let anchorRect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        if let trigger = dismissalTrigger, trigger.window === parent {
            triggerFrame = parent.convertToScreen(trigger.convert(trigger.bounds, to: nil))
        } else { triggerFrame = anchorRect }
        let visible = parent.screen?.visibleFrame ?? anchorRect
        // A floating trigger can be as small as the reminder itself.
        let parentFrame = parent.styleMask.contains(.nonactivatingPanel) ? nil : parent.frame
        var origin = Self.origin(anchor: anchorRect, panelSize: window.frame.size, visible: visible,
                                 alignment: alignment, gap: gap, inset: inset, parentFrame: parentFrame)
        if constrainToWindow {
            let size = NSSize(width: max(0, window.frame.width - inset * 2), height: max(0, window.frame.height - inset * 2))
            let surface = MeetPopoverPlacement.surfaceOrigin(size: size, trigger: anchorRect, bounds: bounds)
            origin = NSPoint(x: surface.x - inset, y: surface.y - inset)
        }
        if window.frame.origin != origin { window.setFrameOrigin(origin) }
        let opensUp = origin.y + inset >= anchorRect.maxY
        popAnchor = alignment == .trailing ? (opensUp ? .bottomTrailing : .topTrailing) : (opensUp ? .bottomLeading : .topLeading)
        placedSize = window.frame.size
    }
    /// Keep the visible surface inside both the parent and the usable screen.
    /// Transparent shadow margins may extend past those bounds.
    static func origin(anchor: NSRect, panelSize: NSSize, visible: NSRect,
                       alignment: HorizontalAlignment, gap: CGFloat, inset: CGFloat, parentFrame: NSRect? = nil) -> NSPoint {
        let intersection = parentFrame.map { visible.intersection($0) } ?? visible
        let bounds = intersection.isEmpty ? visible : intersection
        let width = panelSize.width - 2 * inset
        let height = panelSize.height - 2 * inset
        var surface = NSPoint(x: alignment == .trailing ? anchor.maxX - width : anchor.minX,
                              y: anchor.minY - height - gap)
        if surface.y < bounds.minY { surface.y = anchor.maxY + gap }
        surface.x = min(max(surface.x, bounds.minX), max(bounds.minX, bounds.maxX - width))
        surface.y = min(max(surface.y, bounds.minY), max(bounds.minY, bounds.maxY - height))
        return NSPoint(x: surface.x - inset, y: surface.y - inset)
    }
    // Screen-space geometry also handles the transparent shadow margin and the trigger's own toggle.
    func handle(_ event: NSEvent) -> NSEvent? {
        // A color panel attached by the icon picker is part of this interaction.
        if let panel, let window = event.window, window.parent === panel { return event }
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers.isEmpty, let responder = panel?.markedTextResponder(for: event),
               [53, 125, 126, 36, 76].contains(event.keyCode) {
                if event.keyCode == 53 { responder.keyDown(with: event); return nil }
                return event
            }
            // Command equivalents may target the parent while this panel is not key.
            // Consume all handled menu/picker keys before AppKit chooses a responder.
            if panel?.handleKeyDown(event) == true { return nil }
            if event.keyCode == 53 {
                if !event.isARepeat { cancelAndDismiss() }
                return nil
            }
        } else if let panel {
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            let inset = MeetLayout.shadowRadius + MeetLayout.shadowY
            if MeetPopoverDismissal.shouldDismiss(click: point,
                popover: panel.frame.insetBy(dx: inset, dy: inset), trigger: triggerFrame) { dismiss() }
        }
        return event
    }
    private func installDismissal(parent: NSWindow) {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        var pairs: [(Notification.Name, AnyObject)] = [
            (NSWindow.willCloseNotification, parent),
            (NSWindow.willMoveNotification, parent),
            (NSWindow.didResizeNotification, parent)
        ]
        if onCancel == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in self?.dismiss() }
            pairs.insert((NSApplication.didResignActiveNotification, NSApp as AnyObject), at: 0)
        }
        for (name, object) in pairs {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            })
        }
    }
    func cancelAndDismiss() {
        let cancel = onCancel
        cancel?()
        dismiss()
    }
    func dismiss() {
        presented?.wrappedValue = false
        close()
    }
    /// Closes now; the owner's binding turns false on the next turn, outside the SwiftUI update that opened another popover.
    func dismissAfterUpdate() {
        let binding = presented
        close()
        DispatchQueue.main.async { binding?.wrappedValue = false }
    }
    /// An AppKit/autorelease owner may keep a closed host briefly: release its SwiftUI graph now
    /// rather than waiting for the host to deallocate.
    private static func release(_ host: MeetPopoverHostingView) {
        host.rootView = AnyView(EmptyView())
        // A detached host will not get another window layout pass. Finish
        // dismantling its native views and onDisappear work synchronously.
        host.layoutSubtreeIfNeeded()
        host.layer?.removeAllAnimations(); host.layer?.contents = nil
        host.wantsLayer = false; host.layer = nil
    }
    func close() {
        MeetOpenPopovers.closed(self)
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }; localMonitor = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }; globalMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        let closingPanel = panel, closingHost = host
        closingHost?.sizeInvalidated = nil
        panel = nil
        host = nil
        anchor = nil
        content = AnyView(EmptyView())
        presented = nil
        onCancel = nil
        guard let closingPanel else { if let closingHost { Self.release(closingHost) }; return }
        closingPanel.keyHandler = nil
        closingPanel.presenter = nil
        let parent = closingPanel.parent
        let wasKey = closingPanel.isKeyWindow
        parent?.removeChildWindow(closingPanel)
        if wasKey { parent?.makeKey() }
        guard closingPanel.isVisible, let closingHost else {
            closingPanel.close(); closingPanel.contentView = nil
            if let closingHost { Self.release(closingHost) }
            return
        }
        // The surface fades out (MeetMotion.popOut) before its SwiftUI graph is released;
        // the presenter's own content and binding are already gone. Reduce Motion keeps this fade.
        closingPanel.ignoresMouseEvents = true
        // Detached from its parent, the panel would drop behind it at the click that closed it.
        closingPanel.level = .popUpMenu
        closingPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = MeetMotion.popOut
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            closingPanel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                closingPanel.close(); closingPanel.contentView = nil
                Self.release(closingHost)
            }
        })
    }
}

/// A popover's surface grows from the trigger's edge, 0.97 → 1 with a fade (MeetMotion.popIn).
/// Never from scale 0; Reduce Motion keeps the fade only.
struct MeetPopIn: ViewModifier {
    let anchor: UnitPoint
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .animation(MeetMotion.popIn) { $0
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown || reduceMotion ? 1 : MeetMotion.popScale, anchor: anchor) }
            .onAppear { shown = true }
    }
}
