import SwiftUI
import AppKit

/// A plain multiline document without an inner scroll view: the Settings page
/// scrolls, while the field grows with its text and keeps native editing/undo.
struct SummaryPromptField: NSViewRepresentable {
    static let minimumHeight: CGFloat = 188
    @Binding var text: String
    @Binding var focused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> TextView {
        let view = TextView()
        view.isRichText = false
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.setAccessibilityLabel("Summary prompt")
        view.delegate = context.coordinator
        view.focusChanged = { focused in
            DispatchQueue.main.async {
                guard context.coordinator.parent.focused != focused else { return }
                context.coordinator.parent.focused = focused
            }
        }
        return view
    }
    func updateNSView(_ view: TextView, context: Context) {
        context.coordinator.parent = self
        if view.string != text { view.string = text }
        let style = MeetType.footnote
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = style.lineHeight
        paragraph.maximumLineHeight = style.lineHeight
        let attributes: [NSAttributedString.Key: Any] = [
            .font: MeetTypography.font(size: style.size, weight: style.weight) as NSFont,
            .foregroundColor: NSColor(MeetColor.textPrimary.color),
            .kern: style.tracking, .paragraphStyle: paragraph
        ]
        view.textStorage?.setAttributes(attributes, range: NSRange(location: 0, length: view.textStorage?.length ?? 0))
        view.typingAttributes = attributes
        view.insertionPointColor = NSColor(MeetColor.accentDefault.color)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TextView, context: Context) -> CGSize? {
        guard let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        let width = proposal.width ?? MeetLayout.content
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: max(MeetType.footnote.lineHeight, ceil(height)))
    }
    final class TextView: NSTextView {
        var focusChanged: (Bool) -> Void = { _ in }
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { focusChanged(true) }
            return accepted
        }
        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { focusChanged(false) }
            return accepted
        }
        override func cancelOperation(_ sender: Any?) {
            guard !hasMarkedText() else { return }
            window?.makeFirstResponder(nil)
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SummaryPromptField
        init(_ parent: SummaryPromptField) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            view.invalidateIntrinsicContentSize()
        }
    }
}
