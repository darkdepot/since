import AppKit
import SwiftUI

/// Tracks one active in-place edit session per screen (owner ID, field, generation token,
/// starting baseline, and refused flag), so delayed completions from an older field or
/// record are ignored and leaving a record flushes only un-refused edits.
struct InPlaceEditSession<Field: Hashable> {
    var field: Field?
    var ownerID: UUID?
    var token = UUID()
    var refused: Field?
    var base = ""

    mutating func begin(_ field: Field, ownerID: UUID, base: String) {
        self.field = field; self.ownerID = ownerID; self.base = base; self.refused = nil; self.token = UUID()
    }
    mutating func clear() { field = nil; ownerID = nil; refused = nil; token = UUID() }
    func matches(_ field: Field, ownerID: UUID, token: UUID) -> Bool {
        self.field == field && self.ownerID == ownerID && self.token == token
    }
}

/// In-place title and description editor (Notion/Linear style): the text stays where it
/// was in the same font, size, color and line height; no box, fill or focus ring, only the
/// accent caret. The resting `Text` keeps laying out underneath (transparent), so the height
/// follows the text and nothing below jumps; it also shows the placeholder.
///
/// Single line: Return saves, line breaks become spaces. Multiline: Return is a new line,
/// ⌘Return saves. Both: Tab / Shift-Tab and leaving the field save, Esc cancels.
struct MeetInPlaceTextEditor: View {
    enum LimitMode: Equatable {
        /// Cuts typed or pasted text to `limit` characters and shows `MeetLimitCaption` from 90%.
        case truncate
        /// Rejects any edit whose text exceeds `limit` characters, keeping the previous text
        /// and showing the limit caption at `limit` or after a rejected edit.
        case reject
    }

    enum CommitKind: Equatable {
        /// Explicit keyboard confirmation (Return, ⌘Return, Tab, Shift-Tab): retries even after a prior refusal.
        case submit
        /// Focus loss, click outside, or view teardown: never retries a write that was already refused.
        case blur
    }

    @Binding var text: String
    let style: MeetDocumentType
    var color: MeetColor = .textPrimary
    var placeholder = ""
    var multiline = false
    var limit = PromiseLimit.text
    var limitMode: LimitMode = .truncate
    var accessibilityName = ""
    var accessibilityIdentifier: String? = nil
    var commit: (String, CommitKind) -> Bool
    var cancel: () -> Void
    @State private var limitRejected = false
    @Environment(\.meetNativeControls) private var nativeControls

    init(text: Binding<String>, style: MeetDocumentType, color: MeetColor = .textPrimary,
         placeholder: String = "", multiline: Bool = false, limit: Int = PromiseLimit.text,
         limitMode: LimitMode = .truncate, accessibilityName: String = "",
         accessibilityIdentifier: String? = nil,
         tryCommit: @escaping (String, CommitKind) -> Bool, cancel: @escaping () -> Void) {
        _text = text
        self.style = style
        self.color = color
        self.placeholder = placeholder
        self.multiline = multiline
        self.limit = limit
        self.limitMode = limitMode
        self.accessibilityName = accessibilityName
        self.accessibilityIdentifier = accessibilityIdentifier
        self.commit = tryCommit
        self.cancel = cancel
    }

    init(text: Binding<String>, style: MeetDocumentType, color: MeetColor = .textPrimary,
         placeholder: String = "", multiline: Bool = false, limit: Int = PromiseLimit.text,
         limitMode: LimitMode = .truncate, accessibilityName: String = "",
         accessibilityIdentifier: String? = nil,
         commit: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.init(text: text, style: style, color: color, placeholder: placeholder, multiline: multiline,
                  limit: limit, limitMode: limitMode, accessibilityName: accessibilityName,
                  accessibilityIdentifier: accessibilityIdentifier,
                  tryCommit: { _, _ in commit(); return true }, cancel: cancel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s050) {
            editor
            limitCaption
        }
    }

    @ViewBuilder private var limitCaption: some View {
        switch limitMode {
        case .truncate:
            // The limit shows before the editor cuts the text.
            MeetLimitCaption(count: text.count, limit: limit)
        case .reject:
            if text.count == limit || limitRejected {
                Text("\(limit) characters max").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    .meetShellMeasurement("card-text-limit-caption")
            }
        }
    }

    private var editor: some View {
        let leading = MeetInPlaceTextView.TextView.extraLeading(style) / 2
        let fractionalOffset = leading - leading.rounded(.down)
        return Group {
            if nativeControls {
                Text(MeetInPlaceTextEditor.layoutText(text, placeholder: placeholder))
                    .meetDocumentText(style)
                    .foregroundStyle(MeetColor.textTertiary.color.opacity(text.isEmpty ? 1 : 0))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                    .overlay {
                        MeetInPlaceTextView(text: $text, style: style, color: color, multiline: multiline,
                                            limit: limit, limitMode: limitMode,
                                            accessibilityName: accessibilityName.isEmpty ? placeholder : accessibilityName,
                                            accessibilityIdentifier: accessibilityIdentifier,
                                            onLimitRejected: { limitRejected = $0 },
                                            tryCommit: commit, cancel: cancel)
                            .offset(y: fractionalOffset)
                    }
            } else {
                Text(MeetInPlaceTextEditor.layoutText(text, placeholder: placeholder))
                    .meetDocumentText(style)
                    .foregroundStyle((text.isEmpty ? MeetColor.textTertiary : color).color)
                    .fixedSize(horizontal: false, vertical: true)
                    .overlay(alignment: text.isEmpty ? .topLeading : .bottomTrailing) {
                        Rectangle().fill(MeetColor.accentDefault.color)
                            .frame(width: MeetBorder.thin, height: style.lineHeight)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The text the reserving `Text` lays out: the placeholder while empty, and a trailing
    /// line break keeps its empty last line.
    static func layoutText(_ text: String, placeholder: String) -> String {
        if text.isEmpty { return placeholder.isEmpty ? " " : placeholder }
        return text.hasSuffix("\n") ? text + "\u{200B}" : text
    }
}

struct MeetInPlaceTextView: NSViewRepresentable {
    @Binding var text: String
    let style: MeetDocumentType
    var color: MeetColor
    var multiline: Bool
    var limit: Int
    var limitMode: MeetInPlaceTextEditor.LimitMode = .truncate
    var accessibilityName: String
    var accessibilityIdentifier: String? = nil
    var onLimitRejected: (Bool) -> Void = { _ in }
    var commit: (String, MeetInPlaceTextEditor.CommitKind) -> Bool
    var cancel: () -> Void

    init(text: Binding<String>, style: MeetDocumentType, color: MeetColor, multiline: Bool, limit: Int,
         limitMode: MeetInPlaceTextEditor.LimitMode = .truncate, accessibilityName: String,
         accessibilityIdentifier: String? = nil, onLimitRejected: @escaping (Bool) -> Void = { _ in },
         tryCommit: @escaping (String, MeetInPlaceTextEditor.CommitKind) -> Bool, cancel: @escaping () -> Void) {
        _text = text; self.style = style; self.color = color; self.multiline = multiline; self.limit = limit
        self.limitMode = limitMode; self.accessibilityName = accessibilityName
        self.accessibilityIdentifier = accessibilityIdentifier; self.onLimitRejected = onLimitRejected
        self.commit = tryCommit; self.cancel = cancel
    }

    init(text: Binding<String>, style: MeetDocumentType, color: MeetColor, multiline: Bool, limit: Int,
         limitMode: MeetInPlaceTextEditor.LimitMode = .truncate, accessibilityName: String,
         accessibilityIdentifier: String? = nil, onLimitRejected: @escaping (Bool) -> Void = { _ in },
         commit: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.init(text: text, style: style, color: color, multiline: multiline, limit: limit, limitMode: limitMode,
                  accessibilityName: accessibilityName, accessibilityIdentifier: accessibilityIdentifier,
                  onLimitRejected: onLimitRejected, tryCommit: { _, _ in commit(); return true }, cancel: cancel)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> TextView {
        let view = TextView(usingTextLayoutManager: false)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.focusRingType = .none
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        view.setAccessibilityLabel(accessibilityName)
        if let accessibilityIdentifier { view.setAccessibilityIdentifier(accessibilityIdentifier) }
        view.apply(style: style, color: color)
        view.string = text
        view.applyAttributes()
        return view
    }
    func updateNSView(_ view: TextView, context: Context) {
        context.coordinator.parent = self
        view.setAccessibilityLabel(accessibilityName)
        if let accessibilityIdentifier { view.setAccessibilityIdentifier(accessibilityIdentifier) }
        view.apply(style: style, color: color)
        if view.string != text, !view.hasMarkedText() {
            view.string = text
            view.applyAttributes()
        }
    }
    static func dismantleNSView(_ view: TextView, coordinator: Coordinator) {
        view.stopMonitoring()
        // Removed without losing focus (the page or window went away): keep what was typed,
        // unless this draft was already rejected.
        if !coordinator.refusedCommit { coordinator.finish(.commit, in: view, kind: .blur, dismantling: true) }
    }

    enum Ending { case commit, cancel }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MeetInPlaceTextView
        private(set) var finished = false
        private(set) var refusedCommit = false
        private var ending: Ending = .commit
        private var pendingCommitKind: MeetInPlaceTextEditor.CommitKind = .blur
        init(_ parent: MeetInPlaceTextView) { self.parent = parent }

        static func singleLine(_ value: String) -> String {
            value.components(separatedBy: .newlines).joined(separator: " ")
        }
        static func clean(_ value: String, multiline: Bool, limit: Int) -> String {
            let line = multiline ? value : singleLine(value)
            return line.count > limit ? String(line.prefix(limit)) : line
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            guard parent.limitMode == .reject, let replacement = replacementString else { return true }
            let proposed = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
            let normalized = parent.multiline ? proposed : Self.singleLine(proposed)
            let current = parent.multiline ? textView.string : Self.singleLine(textView.string)
            // Pure deletions may shorten an already-over-limit imported title; any non-empty
            // insertion or paste that leaves the text over the limit is rejected as a whole.
            if normalized.count <= parent.limit || (replacement.isEmpty && normalized.count < current.count) {
                parent.onLimitRejected(normalized.count > parent.limit)
                return true
            }
            parent.onLimitRejected(true)
            return false
        }

        func textDidBeginEditing(_ notification: Notification) {
            finished = false
        }

        /// Cleans what AppKit put in the view (a paste included) and passes it on.
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? TextView else { return }
            refusedCommit = false
            sync(view, fromUserEdit: true)
        }
        @discardableResult
        func sync(_ view: TextView, fromUserEdit: Bool = true, writeBinding: Bool = true) -> String {
            guard !view.hasMarkedText() else { return parent.text }
            switch parent.limitMode {
            case .truncate:
                if !fromUserEdit && view.string == parent.text { return parent.text }
                let cleaned = Self.clean(view.string, multiline: parent.multiline, limit: parent.limit)
                if writeBinding && cleaned != view.string {
                    let caret = min(view.selectedRange().location, (cleaned as NSString).length)
                    view.string = cleaned
                    view.setSelectedRange(NSRange(location: caret, length: 0))
                }
                if writeBinding {
                    view.applyAttributes()
                    if parent.text != cleaned { parent.text = cleaned }
                }
                return cleaned
            case .reject:
                if !fromUserEdit && view.string == parent.text { return parent.text }
                let line = parent.multiline ? view.string : Self.singleLine(view.string)
                if line != parent.text, line.count > parent.limit {
                    if writeBinding {
                        view.string = parent.text
                        view.applyAttributes()
                        parent.onLimitRejected(true)
                    }
                    return parent.text
                }
                if writeBinding && line != view.string {
                    let caret = min(view.selectedRange().location, (line as NSString).length)
                    view.string = line
                    view.setSelectedRange(NSRange(location: caret, length: 0))
                }
                if writeBinding {
                    view.applyAttributes()
                    parent.onLimitRejected(false)
                    if parent.text != line { parent.text = line }
                }
                return line
            }
        }
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let view = textView as? TextView else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if view.hasMarkedText() { return false }
                if parent.multiline { return false }
                if MeetOpenDialogs.isPresented(in: view.window) { return true }
                end(.commit, view, kind: .submit); return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                if view.hasMarkedText() { return false }
                if MeetOpenDialogs.isPresented(in: view.window) { return true }
                end(.commit, view, kind: .submit); return true
            case #selector(NSResponder.cancelOperation(_:)):
                if view.hasMarkedText() { return true }
                if MeetOpenDialogs.dismissTopmost(in: view.window) { return true }
                end(.cancel, view); return true
            default: return false
            }
        }
        func textDidEndEditing(_ notification: Notification) {
            guard let view = notification.object as? TextView else { return }
            finish(ending, in: view, kind: pendingCommitKind)
        }
        /// Esc, ⌘Return and Tab end the edit by resigning the view; `textDidEndEditing` finishes it.
        func end(_ how: Ending, _ view: TextView, kind: MeetInPlaceTextEditor.CommitKind = .blur) {
            ending = how
            pendingCommitKind = how == .commit ? kind : .blur
            if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) } else { finish(how, in: view, kind: pendingCommitKind) }
        }
        func finish(_ how: Ending, in view: TextView, kind: MeetInPlaceTextEditor.CommitKind = .blur, dismantling: Bool = false) {
            guard !finished else { return }
            finished = true
            pendingCommitKind = .blur
            let committedText = how == .commit ? sync(view, fromUserEdit: false, writeBinding: !dismantling) : parent.text
            if how == .cancel {
                view.stopMonitoring()
                let cancel = parent.cancel
                // After this event: the page swaps the editor for its text.
                DispatchQueue.main.async { cancel() }
                return
            }
            let commit = parent.commit
            // After this event: the page swaps the editor for its text, or refuses and keeps it open.
            DispatchQueue.main.async { [weak self, weak view] in
                let accepted = commit(committedText, kind)
                guard let self, let view else { return }
                if accepted {
                    view.stopMonitoring()
                } else {
                    self.finished = false
                    self.ending = .commit
                    self.refusedCommit = true
                    if let window = view.window {
                        view.startMonitoring()
                        if kind == .submit { window.makeFirstResponder(view) }
                    }
                }
            }
        }
    }

    final class TextView: NSTextView {
        weak var coordinator: Coordinator?
        private var style = MeetType.docBody
        private var colorRole: MeetColor = .textPrimary
        private var appliedOnce = false
        private var monitors: [Any] = []
        private var pendingClickInWindow: NSPoint?

        func apply(style: MeetDocumentType, color: MeetColor) {
            guard !appliedOnce || style != self.style || color != self.colorRole else { return }
            appliedOnce = true
            self.style = style; self.colorRole = color
            applyAttributes()
        }
        func apply(style: MeetDocumentType, color: NSColor) {
            self.appliedOnce = true
            self.style = style
            self.customColor = color
            applyAttributes()
        }
        private var customColor: NSColor?
        private var resolvedNSColor: NSColor { customColor ?? NSColor(colorRole.color) }

        var attributes: [NSAttributedString.Key: Any] {
            let font = MeetTypography.font(size: style.size, weight: style.weight) as NSFont
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = Self.extraLeading(style)
            return [.font: font, .kern: style.tracking, .paragraphStyle: paragraph, .foregroundColor: resolvedNSColor]
        }
        /// The leading `meetDocumentText` adds: the same lines as the resting `Text`.
        static func extraLeading(_ style: MeetDocumentType) -> CGFloat {
            let font = MeetTypography.font(size: style.size, weight: style.weight) as NSFont
            return max(0, style.lineHeight - NSLayoutManager().defaultLineHeight(for: font))
        }
        func applyAttributes() {
            let attributes = attributes
            // NSTextView truncates fractional textContainerInset; the SwiftUI wrapper
            // compensates the fractional remainder so glyphs sit on the resting baseline.
            textContainerInset = NSSize(width: 0, height: (Self.extraLeading(style) / 2).rounded(.down))
            if let storage = textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
            typingAttributes = attributes
            insertionPointColor = NSColor(MeetColor.accentDefault.color)
            selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyAttributes()
        }
        override var acceptsFirstResponder: Bool { true }
        /// VoiceOver and other assistive apps set the text without typing: pass it on as typing does.
        override func setAccessibilityValue(_ value: Any?) {
            super.setAccessibilityValue(value)
            coordinator?.sync(self, fromUserEdit: true)
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard let window else { return }
            pendingClickInWindow = MeetEditClickPoint.consume(for: window)
            startMonitoring()
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, !(self.coordinator?.finished ?? true) else { return }
                window.makeFirstResponder(self)
                if let container = self.textContainer { self.layoutManager?.ensureLayout(for: container) }
                let length = (self.string as NSString).length
                let location: Int
                if let clickInWindow = self.pendingClickInWindow {
                    self.pendingClickInWindow = nil
                    let point = self.convert(clickInWindow, from: nil)
                    location = self.bounds.contains(point) ? min(self.characterIndexForInsertion(at: point), length) : length
                } else {
                    location = length
                }
                self.setSelectedRange(NSRange(location: location, length: 0))
            }
        }
        func startMonitoring() {
            stopMonitoring()
            guard window != nil else { return }
            // Esc, ⌘Return and Tab reach the field before the window's shortcuts (the promise
            // window closes on Esc); a click elsewhere saves (non-focusable text keeps the focus).
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
                guard let self, let coordinator = self.coordinator, event.window === self.window,
                      self.window?.firstResponder === self, !self.hasMarkedText(),
                      !MeetOpenDialogs.isPresented(in: self.window) else { return event }
                if event.keyCode == 53 { coordinator.end(.cancel, self); return nil }
                if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.contains(.command) {
                    coordinator.end(.commit, self, kind: .submit); return nil
                }
                if event.keyCode == 48 {
                    let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    if mods.isEmpty || mods == .shift {
                        coordinator.end(.commit, self, kind: .submit); return nil
                    }
                }
                return event
            }) { monitors.append(monitor) }
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
                guard let self, event.window === self.window, self.window?.firstResponder === self,
                      !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                self.coordinator?.end(.commit, self)
                return event
            }) { monitors.append(monitor) }
        }
        func stopMonitoring() {
            monitors.forEach(NSEvent.removeMonitor)
            monitors.removeAll()
        }
    }
}
