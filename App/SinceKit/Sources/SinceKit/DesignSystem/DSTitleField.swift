import AppKit
import SwiftUI

/// Single-line in-place field kept for fixed-height Settings and property rows
/// (profile name, person role, company domain).
struct MeetTitleField: NSViewRepresentable {
    @Binding var text: String
    var commit: () -> Void
    var escape: (() -> Void)? = nil
    var style: MeetType = .footnote
    private var metrics: MeetDocumentType { style.documentType }
    var placeholder = ""
    var accessibilityName = "Meeting title"
    /// Character limit that cuts a long paste to fit the data layer.
    var limit: Int = PersonFieldLimit.text

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field(wrappingLabelWithString: text)
        field.isEditable = true; field.isSelectable = true
        field.maximumNumberOfLines = 1
        field.cell?.wraps = false; field.cell?.isScrollable = true
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.textStyle = style
        field.font = MeetTypography.font(size: metrics.size, weight: metrics.weight) as NSFont
        // The SwiftUI background owns the placeholder, including during field editing.
        field.delegate = context.coordinator
        field.setAccessibilityLabel(accessibilityName)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil { field.attributedStringValue = NSAttributedString(string: text, attributes: Self.attributes(metrics)) }
        field.textColor = NSColor(MeetColor.textPrimary.color)
        field.applyEditorAttributes()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? MeetLayout.content, height: metrics.lineHeight)
    }
    private static func attributes(_ style: MeetDocumentType) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = extraLeading(style)
        paragraph.lineBreakMode = .byTruncatingTail
        return [.font: MeetTypography.font(size: style.size, weight: style.weight) as NSFont,
                .kern: style.tracking, .paragraphStyle: paragraph,
                .foregroundColor: NSColor(MeetColor.textPrimary.color)]
    }
    private static func extraLeading(_ style: MeetDocumentType) -> CGFloat {
        max(0, style.lineHeight - NSLayoutManager().defaultLineHeight(for: MeetTypography.font(size: style.size, weight: style.weight) as NSFont))
    }
    static func dismantleNSView(_ field: Field, coordinator: Coordinator) { field.stopMonitoring() }

    private final class TitleCell: NSTextFieldCell {
        var metrics: MeetDocumentType = MeetType.docTitle
        override func drawingRect(forBounds rect: NSRect) -> NSRect {
            rect.insetBy(dx: 0, dy: MeetTitleField.extraLeading(metrics) / 2)
        }
        override func titleRect(forBounds rect: NSRect) -> NSRect { drawingRect(forBounds: rect) }
        override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText,
                             delegate: Any?, start selStart: Int, length selLength: Int) {
            // NSTextView truncates fractional textContainerInset. Preserve the
            // missing fraction in the editor's frame, using the resting leading.
            let leading = MeetTitleField.extraLeading(metrics) / 2
            super.select(withFrame: rect.offsetBy(dx: 0, dy: leading - leading.rounded(.down)),
                         in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
        }
        // Use the same paragraph layout as the field editor. The stock cell
        // draws a single-line baseline differently even with matching attributes.
        override func drawInterior(withFrame rect: NSRect, in controlView: NSView) {
            guard (controlView as? NSTextField)?.currentEditor() == nil else { return }
            var textRect = drawingRect(forBounds: rect)
            let insets = controlView.alignmentRectInsets
            textRect.origin.x += insets.left
            textRect.size.width -= insets.left + insets.right
            attributedStringValue.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }
    final class Field: NSTextField {
        override class var cellClass: AnyClass? {
            get { TitleCell.self }
            set { }
        }
        var textStyle: MeetType = .footnote { didSet { updateCellMetrics() } }
        var metrics: MeetDocumentType { textStyle.documentType }
        private func updateCellMetrics() { (cell as? TitleCell)?.metrics = metrics }
        private var clickMonitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard let window else { return }
            MeetEditClickPoint.clear()
            formatter = AttributesFormatter { [weak self] in
                MeetTitleField.attributes(self?.metrics ?? MeetType.footnote.documentType)
            }
            // Nonfocusable transcript text does not resign AppKit's field editor on click.
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                self?.finishIfOutside(event)
                return event
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.focusAtEnd(in: window)
            }
        }
        func focusAtEnd(in window: NSWindow) {
            guard self.window === window, currentEditor() == nil else { return }
            window.makeFirstResponder(self)
            if let editor = currentEditor() as? NSTextView {
                applyEditorAttributes()
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            }
        }
        func applyEditorAttributes() {
            guard let editor = currentEditor() as? NSTextView, let storage = editor.textStorage else { return }
            let style = metrics
            let attributes = MeetTitleField.attributes(style)
            let leading = MeetTitleField.extraLeading(style) / 2
            // AppKit can rebuild existing runs from field.font on entry and from pasted
            // styles on insertion. Typing attributes alone do not style those glyphs.
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            editor.textContainerInset = NSSize(width: 0, height: leading.rounded(.down))
            editor.typingAttributes = attributes
            editor.insertionPointColor = NSColor(MeetColor.accentDefault.color)
        }
        func finishIfOutside(_ event: NSEvent) {
            guard let window, event.window === window, currentEditor() != nil,
                  !bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            window.makeFirstResponder(nil)
        }
        func stopMonitoring() {
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        }
    }
    /// Keeps the field editor's attributed text aligned with the resting style.
    private final class AttributesFormatter: Formatter {
        let attributes: () -> [NSAttributedString.Key: Any]
        init(attributes: @escaping () -> [NSAttributedString.Key: Any]) {
            self.attributes = attributes; super.init()
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func string(for obj: Any?) -> String? { obj as? String }
        override func attributedString(for obj: Any, withDefaultAttributes attrs: [NSAttributedString.Key: Any]? = nil) -> NSAttributedString? {
            guard let text = obj as? String else { return nil }
            return NSAttributedString(string: text, attributes: attributes())
        }
        override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?, for string: String,
                                     errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
            obj?.pointee = string as NSString
            return true
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MeetTitleField
        private var endingWithEscape = false
        init(_ parent: MeetTitleField) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? Field)?.applyEditorAttributes()
        }
        static func singleLine(_ value: String) -> String {
            value.components(separatedBy: .newlines).joined(separator: " ")
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            var value = Self.singleLine(field.stringValue)
            if value.count > parent.limit { value = String(value.prefix(parent.limit)) }
            if value != field.stringValue {
                field.stringValue = value
                if let editor = field.currentEditor() as? NSTextView { editor.string = value }
            }
            (field as? Field)?.applyEditorAttributes()
            parent.text = value
            field.invalidateIntrinsicContentSize()
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if field.stringValue != parent.text { parent.text = Self.singleLine(field.stringValue) }
            field.attributedStringValue = NSAttributedString(string: field.stringValue, attributes: MeetTitleField.attributes(parent.metrics))
            let action = endingWithEscape ? (parent.escape ?? parent.commit) : parent.commit
            endingWithEscape = false
            action()
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)), textView.hasMarkedText() { return true }
            guard selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if textView.string != parent.text { parent.text = Self.singleLine(textView.string) }
            // Ordinary Esc saves; after a failed save the page can dismiss that
            // note's error without issuing the same rejected write again.
            endingWithEscape = selector == #selector(NSResponder.cancelOperation(_:))
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}
