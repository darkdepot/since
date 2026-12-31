import AppKit
import Observation
import SwiftUI

// Destructive confirmation dialog, Linear style: an in-window dialog over
// a scrim, title and consequence, Cancel and a red action. The custom dialog wins over
// NSAlert because it uses the design system's tokens, buttons and light/dark palette.
// Esc and Cancel close it; Return never deletes; ⌘⌫ confirms.

enum MeetConfirmMetrics {
    static let width: CGFloat = 380
}

/// Shared Meet in-window modal dialog frame: scrim, Esc dismiss, card surface, and title/message header.
struct MeetDialog<Content: View>: View {
    let title: String
    let message: String
    var label: String
    var width: CGFloat = MeetConfirmMetrics.width
    var identifier: String
    /// False draws the card alone (component gallery or standalone panel).
    var showsScrim = true
    /// False lets an AppKit panel draw the window shadow instead of clipping SwiftUI's shadow.
    var showsShadow = true
    /// Non-destructive primary action triggered by Return/Enter (e.g. OK or Retry). Nil for confirmations/deletes.
    var primaryAction: (() -> Void)? = nil
    /// Destructive confirmation triggered by ⌘⌫. Nil when the dialog has no delete shortcut.
    var destructiveAction: (() -> Void)? = nil
    var dismiss: () -> Void = {}
    @ViewBuilder var content: Content
    @Environment(\.meetDialogFocus) private var parentFocusTracker
    @State private var localFocusTracker = MeetDialogFocusTracker()
    private var focusTracker: MeetDialogFocusTracker { parentFocusTracker ?? localFocusTracker }

    var body: some View {
        if showsScrim {
            ZStack {
                MeetScrim(action: dismiss)
                card
            }
            .background {
                MeetDialogHost(dismiss: dismiss, primaryAction: primaryAction,
                               destructiveAction: destructiveAction, focusTracker: focusTracker)
                    .allowsHitTesting(false)
            }
            .meetModalExit(dismiss)
        } else { card }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s200) {
            VStack(alignment: .leading, spacing: MeetSpace.s075) {
                Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
                    .fixedSize(horizontal: false, vertical: true)
                if !message.isEmpty {
                    Text(message).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .environment(\.meetDialogFocus, focusTracker)
        .padding(MeetSpace.s250).frame(width: width, alignment: .leading)
        .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
        .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
        .compositingGroup()
        .shadow(color: showsShadow ? MeetColor.shadowPopover.color : .clear,
                radius: showsShadow ? MeetLayout.shadowRadius : 0,
                y: showsShadow ? MeetLayout.shadowY : 0)
        .accessibilityElement(children: .contain).accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct MeetConfirmDialog<Extra: View>: View {
    /// The action button is always destructive red, never the indigo primary.
    static var confirmVariant: MeetButtonVariant { .destructive }
    /// Return does not confirm a delete: only a click or ⌘⌫ does.
    static var returnConfirms: Bool { false }

    let title: String
    let message: String
    let confirmTitle: String
    var label: String
    var width: CGFloat = MeetConfirmMetrics.width
    var identifier: String? = nil
    /// False draws the card alone (component gallery or standalone panel).
    var showsScrim = true
    /// False lets an AppKit panel draw the window shadow instead of clipping SwiftUI's shadow.
    var showsShadow = true
    /// Delete dialogs bind ⌘⌫; other confirmations leave it unset so Return/⌘⌫ never confirm.
    var confirmShortcut: KeyboardShortcut? = KeyboardShortcut(.delete, modifiers: .command)
    var cancel: () -> Void = {}
    var confirm: () -> Void = {}
    @ViewBuilder var extra: Extra

    var body: some View {
        MeetDialog(title: title, message: message, label: label, width: width,
                   identifier: identifier ?? "confirm-dialog", showsScrim: showsScrim,
                   showsShadow: showsShadow,
                   destructiveAction: confirmShortcut == KeyboardShortcut(.delete, modifiers: .command) ? confirm : nil,
                   dismiss: cancel) {
            extra
            HStack(spacing: MeetSpace.s100) {
                Spacer(minLength: 0)
                MeetButton(title: "Cancel", variant: .secondary, action: cancel).meetModalShortcut(.cancelAction)
                    .accessibilityIdentifier((identifier ?? "confirm") + "-cancel")
                MeetButton(title: confirmTitle, variant: Self.confirmVariant, action: confirm)
                    .meetModalShortcut(confirmShortcut)
                    .accessibilityIdentifier((identifier ?? "confirm") + "-confirm")
            }
        }
    }
}

extension MeetConfirmDialog where Extra == EmptyView {
    init(title: String, message: String, confirmTitle: String, label: String, width: CGFloat = MeetConfirmMetrics.width,
         identifier: String? = nil, showsScrim: Bool = true, showsShadow: Bool = true,
         confirmShortcut: KeyboardShortcut? = KeyboardShortcut(.delete, modifiers: .command),
         cancel: @escaping () -> Void = {}, confirm: @escaping () -> Void = {}) {
        self.init(title: title, message: message, confirmTitle: confirmTitle, label: label, width: width, identifier: identifier,
                  showsScrim: showsScrim, showsShadow: showsShadow, confirmShortcut: confirmShortcut,
                  cancel: cancel, confirm: confirm) { EmptyView() }
    }
}

@MainActor final class MeetDialogFocusTracker {
    private var focusedControls: Set<UUID> = []
    var hasFocusedControl: Bool { !focusedControls.isEmpty }
    func setFocused(_ focused: Bool, id: UUID) {
        if focused { focusedControls.insert(id) } else { focusedControls.remove(id) }
    }
}

private struct MeetDialogFocusKey: EnvironmentKey {
    static let defaultValue: MeetDialogFocusTracker? = nil
}

extension EnvironmentValues {
    var meetDialogFocus: MeetDialogFocusTracker? {
        get { self[MeetDialogFocusKey.self] }
        set { self[MeetDialogFocusKey.self] = newValue }
    }
}

private struct MeetDialogFocusModifier: ViewModifier {
    let focused: Bool
    @State private var id = UUID()
    @Environment(\.meetDialogFocus) private var dialogFocus
    func body(content: Content) -> some View {
        content
            .onChange(of: focused, initial: true) { _, value in dialogFocus?.setFocused(value, id: id) }
            .onDisappear { dialogFocus?.setFocused(false, id: id) }
    }
}

extension View {
    func meetDialogFocusable(_ focused: Bool) -> some View { modifier(MeetDialogFocusModifier(focused: focused)) }
}

enum MeetTopLayer: Equatable { case popover, dialog, search, sheet, settings, page }

@MainActor @Observable fileprivate final class MeetOpenDialogsState {
    var revision = 0
}

/// Tracks open modal `MeetDialog` and `MeetPromiseSheet` overlays per window and resolves
/// the single topmost layer (`popover > dialog > search > sheet > settings > page`).
@MainActor enum MeetOpenDialogs {
    enum Kind: Equatable { case dialog, sheet, settings }

    private final class Entry {
        weak var owner: AnyObject?
        weak var window: NSWindow?
        var kind: Kind
        var dismiss: () -> Void
        var primaryAction: (() -> Void)?
        var destructiveAction: (() -> Void)?
        weak var focusTracker: MeetDialogFocusTracker?
        var escapeDismisses: Bool
        var canDismiss: (NSWindow) -> Bool
        /// Keys the dialog handles itself (the trim window's arrows); true consumes the event.
        var keyAction: ((NSEvent) -> Bool)?
        var restoreFocus = true
        init(owner: AnyObject, window: NSWindow, kind: Kind, dismiss: @escaping () -> Void,
             primaryAction: (() -> Void)?, destructiveAction: (() -> Void)?,
             focusTracker: MeetDialogFocusTracker?, escapeDismisses: Bool = false,
             canDismiss: @escaping (NSWindow) -> Bool = { _ in true }) {
            self.owner = owner; self.window = window; self.kind = kind; self.dismiss = dismiss
            self.primaryAction = primaryAction; self.destructiveAction = destructiveAction
            self.focusTracker = focusTracker; self.escapeDismisses = escapeDismisses
            self.canDismiss = canDismiss
        }
    }

    private static let state = MeetOpenDialogsState()
    private static var entries: [Entry] = []
    private static var keyMonitor: Any?

    static var hasOpenDialog: Bool {
        _ = state.revision
        return hasOpen(.dialog)
    }

    static func topLayer(searchPresented: Bool = false, settingsPresented: Bool = false, in window: NSWindow? = nil) -> MeetTopLayer {
        _ = state.revision
        if MeetOpenPopovers.hasOpenPopover(in: window) { return .popover }
        if hasOpen(.dialog, in: window) { return .dialog }
        if searchPresented { return .search }
        if hasOpen(.sheet, in: window) { return .sheet }
        if settingsPresented { return .settings }
        return .page
    }

    static func isPageOnTop(searchPresented: Bool = false, settingsPresented: Bool = false, in window: NSWindow? = nil) -> Bool {
        topLayer(searchPresented: searchPresented, settingsPresented: settingsPresented, in: window) == .page
    }

    static func notifyLayerChanged() { state.revision &+= 1 }

    static func suppressSheetFocusRestore() {
        entries.last(where: { $0.kind == .sheet && $0.owner != nil && $0.window != nil })?.restoreFocus = false
    }

    static func register(owner: AnyObject, in window: NSWindow, kind: Kind = .dialog, dismiss: @escaping () -> Void = {},
                         primaryAction: (() -> Void)? = nil, destructiveAction: (() -> Void)? = nil,
                         focusTracker: MeetDialogFocusTracker? = nil, escapeDismisses: Bool = false,
                         canDismiss: @escaping (NSWindow) -> Bool = { _ in true },
                         keyAction: ((NSEvent) -> Bool)? = nil) {
        prune()
        if let existing = entries.first(where: { $0.owner === owner }) {
            existing.window = window
            existing.kind = kind
            existing.dismiss = dismiss
            existing.primaryAction = primaryAction
            existing.destructiveAction = destructiveAction
            existing.focusTracker = focusTracker
            existing.escapeDismisses = escapeDismisses
            existing.canDismiss = canDismiss
            existing.keyAction = keyAction
        } else {
            entries.append(Entry(owner: owner, window: window, kind: kind, dismiss: dismiss,
                                 primaryAction: primaryAction, destructiveAction: destructiveAction,
                                 focusTracker: focusTracker, escapeDismisses: escapeDismisses,
                                 canDismiss: canDismiss))
            entries.last?.keyAction = keyAction
            state.revision &+= 1
        }
        installMonitorIfNeeded()
    }

    @discardableResult
    static func unregister(owner: AnyObject) -> Bool {
        let shouldRestore = entries.first(where: { $0.owner === owner })?.restoreFocus ?? true
        let before = entries.count
        entries.removeAll { $0.owner == nil || $0.window == nil || $0.owner === owner }
        if entries.count != before { state.revision &+= 1 }
        removeMonitorIfEmpty()
        return shouldRestore
    }

    static func isPresented(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        prune()
        return hasOpen(.dialog, in: window)
    }

    @discardableResult
    static func dismissTopmost(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        prune()
        guard let entry = entries.last(where: { $0.kind == .dialog && $0.window === window }) else { return false }
        entry.dismiss()
        return true
    }

    static func restoreFocus(_ responder: NSResponder?, in window: NSWindow?) {
        DispatchQueue.main.async { [weak responder, weak window] in
            guard let window, window.isVisible, !hasOpen(.dialog, in: window), !hasOpen(.sheet, in: window),
                  let view = responder as? NSView, view.window === window else { return }
            window.makeFirstResponder(view)
        }
    }

    /// Routes keyboard input for the topmost open modal dialog in the event's window.
    /// Active IME composition keeps Esc and Return; otherwise Return fires the dialog's
    /// non-destructive primary action, Esc dismisses, ⌘⌫ confirms delete dialogs only,
    /// only app/window ⌘ shortcuts pass, and Space reaches a keyboard-focused dialog control.
    static func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        prune()
        guard let window = event.window,
              !MeetOpenPopovers.hasOpenPopover(in: window) else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let keyCode = event.keyCode
        let isEscape = keyCode == 53
        let isReturn = keyCode == 36 || keyCode == 76

        // A field that wraps (a vertical TextField) takes Return as a new line, not as the end of editing.
        if isReturn, modifiers.isEmpty, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
           (editor.delegate as? NSTextField)?.cell?.wraps == true, !editor.hasMarkedText() {
            editor.insertNewlineIgnoringFieldEditor(nil); return nil
        }

        guard let entry = entries.last(where: { $0.kind == .dialog && $0.window === window }) else {
            return handleSheetKeyDown(event, in: window, isEscape: isEscape, modifiers: modifiers)
        }

        if (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
            if isEscape, modifiers.isEmpty, let responder = window.firstResponder {
                responder.keyDown(with: event)
                return nil
            }
            if isReturn, modifiers.isEmpty {
                return event
            }
        }

        if isEscape, modifiers.isEmpty {
            if !event.isARepeat { entry.dismiss() }
            return nil
        }
        if isReturn {
            if modifiers.isEmpty, !event.isARepeat { entry.primaryAction?() }
            return nil
        }
        if keyCode == 51, modifiers == .command {
            if !event.isARepeat { entry.destructiveAction?() }
            return nil
        }
        if entry.keyAction?(event) == true { return nil }
        if modifiers.contains(.command) {
            return isAllowedAppCommand(event, modifiers: modifiers) ? event : nil
        }
        if keyCode == 49, modifiers.isEmpty {
            if entry.focusTracker?.hasFocusedControl == true || window.firstResponder is NSButton {
                return event
            }
            return nil
        }
        if keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            let isTextInput = window.firstResponder is NSText || window.firstResponder is NSTextInputClient
            return isTextInput ? nil : event
        }
        return nil
    }

    private static func handleSheetKeyDown(_ event: NSEvent, in window: NSWindow, isEscape: Bool,
                                           modifiers: NSEvent.ModifierFlags) -> NSEvent? {
        guard isEscape, modifiers.isEmpty else { return event }
        if let sheet = entries.last(where: { $0.kind == .sheet && $0.escapeDismisses && $0.window === window }) {
            if (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
                window.firstResponder?.keyDown(with: event); return nil
            }
            if !event.isARepeat { sheet.dismiss() }
            return nil
        }
        guard let settings = entries.last(where: { $0.kind == .settings && $0.escapeDismisses && $0.window === window }),
              settings.canDismiss(window) else { return event }
        if isEditingText(in: window) { return event.isARepeat ? nil : event }
        if !event.isARepeat { settings.dismiss() }
        return nil
    }

    private static func isEditingText(in window: NSWindow) -> Bool {
        if let text = window.firstResponder as? NSText { return text.isEditable }
        if let field = window.firstResponder as? NSTextField { return field.isEditable }
        return false
    }

    private static func hasOpen(_ kind: Kind, in window: NSWindow? = nil) -> Bool {
        entries.contains { $0.kind == kind && $0.owner != nil && $0.window != nil && (window == nil || $0.window === window) }
    }

    private static func commandKey(for event: NSEvent) -> String? {
        if let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1,
           let scalar = chars.unicodeScalars.first, scalar.isASCII { return chars }
        switch event.keyCode {
        case 12: return "q"; case 13: return "w"; case 4: return "h"; case 46: return "m"
        case 3: return "f"; case 43: return ","; case 50: return "`"
        default: return nil
        }
    }

    private static func isAllowedAppCommand(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let key = commandKey(for: event) else { return false }
        switch (modifiers, key) {
        case (.command, ","), (.command, "q"), (.command, "w"), (.command, "h"), (.command, "m"), (.command, "`"),
             ([.command, .shift], "`"), ([.command, .shift], "~"), ([.command, .option], "h"), ([.command, .control], "f"):
            return true
        default: return false
        }
    }

    private static func prune() {
        let before = entries.count
        entries.removeAll { $0.owner == nil || $0.window == nil }
        if entries.count != before { state.revision &+= 1 }
        removeMonitorIfEmpty()
    }

    private static var hasMonitoredEntry: Bool {
        entries.contains { $0.owner != nil && $0.window != nil && ($0.kind == .dialog || $0.escapeDismisses) }
    }

    private static func installMonitorIfNeeded() {
        guard keyMonitor == nil, hasMonitoredEntry else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKeyDown(event)
        }
    }

    private static func removeMonitorIfEmpty() {
        guard !hasMonitoredEntry, let monitor = keyMonitor else { return }
        NSEvent.removeMonitor(monitor)
        keyMonitor = nil
    }
}

struct MeetDialogHost: NSViewRepresentable {
    var kind: MeetOpenDialogs.Kind = .dialog
    var dismiss: () -> Void
    var primaryAction: (() -> Void)? = nil
    var destructiveAction: (() -> Void)? = nil
    var focusTracker: MeetDialogFocusTracker? = nil
    var escapeDismisses = false
    var focusFirstField = false
    var canDismiss: (NSWindow) -> Bool = { _ in true }
    var keyAction: ((NSEvent) -> Bool)? = nil

    func makeNSView(context: Context) -> HostView {
        let view = HostView(kind: kind, dismiss: dismiss, primaryAction: primaryAction,
                            destructiveAction: destructiveAction, focusTracker: focusTracker,
                            escapeDismisses: escapeDismisses, focusFirstField: focusFirstField,
                            canDismiss: canDismiss)
        view.keyAction = keyAction
        view.presented = context.environment.meetModalPresented
        return view
    }

    func updateNSView(_ view: HostView, context: Context) {
        // A leaving window (`MeetModal`) gives Esc, ⌘⌫ and Return back to the page at once.
        view.presented = context.environment.meetModalPresented
        view.kind = kind
        view.dismiss = dismiss
        view.primaryAction = primaryAction
        view.destructiveAction = destructiveAction
        view.focusTracker = focusTracker
        view.escapeDismisses = escapeDismisses
        view.focusFirstField = focusFirstField
        view.canDismiss = canDismiss
        view.keyAction = keyAction
        view.syncRegistration()
    }

    static func dismantleNSView(_ view: HostView, coordinator: ()) {
        view.unregister()
    }

    final class HostView: NSView {
        var kind: MeetOpenDialogs.Kind
        var dismiss: () -> Void
        var primaryAction: (() -> Void)?
        var destructiveAction: (() -> Void)?
        weak var focusTracker: MeetDialogFocusTracker?
        var escapeDismisses: Bool
        var focusFirstField: Bool
        var canDismiss: (NSWindow) -> Bool
        var keyAction: ((NSEvent) -> Bool)?
        var presented = true
        private var registered = false
        private weak var previousResponder: NSResponder?
        private weak var previousWindow: NSWindow?

        init(kind: MeetOpenDialogs.Kind, dismiss: @escaping () -> Void, primaryAction: (() -> Void)?,
             destructiveAction: (() -> Void)?, focusTracker: MeetDialogFocusTracker?,
             escapeDismisses: Bool, focusFirstField: Bool, canDismiss: @escaping (NSWindow) -> Bool) {
            self.kind = kind; self.dismiss = dismiss; self.primaryAction = primaryAction
            self.destructiveAction = destructiveAction; self.focusTracker = focusTracker
            self.escapeDismisses = escapeDismisses; self.focusFirstField = focusFirstField
            self.canDismiss = canDismiss
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncRegistration()
        }

        func syncRegistration() {
            if let window, presented {
                let firstMount = !registered
                registered = true
                MeetOpenDialogs.register(owner: self, in: window, kind: kind, dismiss: dismiss,
                                         primaryAction: primaryAction,
                                         destructiveAction: destructiveAction,
                                         focusTracker: focusTracker,
                                         escapeDismisses: escapeDismisses,
                                         canDismiss: canDismiss, keyAction: keyAction)
                if firstMount, kind == .sheet {
                    previousWindow = window
                    previousResponder = window.firstResponder === window ? nil : window.firstResponder
                    window.makeFirstResponder(nil)
                    if focusFirstField {
                        DispatchQueue.main.async { [weak self, weak window] in
                            guard let self, let window else { return }
                            self.focusFirstEditableField(in: window)
                        }
                    }
                }
            } else if registered {
                unregister()
            }
        }

        private func focusFirstEditableField(in window: NSWindow) {
            guard self.window === window, registered,
                  !MeetOpenPopovers.hasOpenPopover(in: window), !MeetOpenDialogs.isPresented(in: window),
                  let root = window.contentView else { return }
            root.layoutSubtreeIfNeeded()
            let cardRect = convert(bounds, to: nil)
            guard !cardRect.isEmpty else { return }
            var fields: [(field: NSTextField, rect: NSRect)] = []
            // A window that is still fading out (`MeetModal`) takes no clicks: a click on its field
            // reaches the new window, so only fields a click reaches can take the caret.
            func reachable(_ field: NSTextField, _ rect: NSRect) -> Bool {
                let point = NSPoint(x: rect.midX, y: rect.midY)
                guard let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point) else { return false }
                return hit === field || hit.isDescendant(of: field)
            }
            func collect(_ view: NSView) {
                if view is NSSplitView || view.isHidden { return }
                if let field = view as? NSTextField, field.isEditable, field.acceptsFirstResponder {
                    let rect = field.convert(field.bounds, to: nil)
                    if cardRect.intersects(rect), reachable(field, rect) { fields.append((field, rect)) }
                    return
                }
                view.subviews.forEach(collect)
            }
            collect(root)
            guard let first = fields.max(by: { abs($0.rect.maxY - $1.rect.maxY) > 1 ? $0.rect.maxY < $1.rect.maxY : $0.rect.minX > $1.rect.minX })?.field else { return }
            if window.firstResponder !== first.currentEditor() { window.makeFirstResponder(first) }
            if let editor = first.currentEditor() as? NSTextView {
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            }
        }

        func unregister() {
            guard registered else { return }
            registered = false
            // A leaving sheet's field gives up the keys at once; the page's responder comes back below.
            if kind == .sheet, let window, let field = window.firstResponder as? NSView,
               field.convert(field.bounds, to: nil).intersects(convert(bounds, to: nil)) {
                window.makeFirstResponder(nil)
            }
            let shouldRestore = MeetOpenDialogs.unregister(owner: self)
            if kind == .sheet {
                let (responder, window) = (previousResponder, previousWindow)
                previousResponder = nil; previousWindow = nil
                if shouldRestore, let window, let responder { MeetOpenDialogs.restoreFocus(responder, in: window) }
            }
        }
    }
}
