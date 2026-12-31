import AppKit
import SwiftUI

// Promise comments: cards in Activity
// with one level of replies, the composer at the bottom. Behaviour follows Linear issue comments.

enum DSPromiseCommentMetrics {
    /// Card: 12 top, 14 bottom, 16 sides, 8 between header and body.
    static let cardTop: CGFloat = 12
    static let cardBottom: CGFloat = 14
    static let cardSide: CGFloat = 16
    static let avatar: CGFloat = 20
    /// The body starts under the author name: avatar 20 + gap 8.
    static let bodyIndent: CGFloat = 28
    static let more: CGFloat = 20
    static let send: CGFloat = 28
    static let threadTop: CGFloat = 12
    static let threadGap: CGFloat = 12
    static let composerTop: CGFloat = 16
    static let body = DSDocumentType(size: 14, lineHeight: 20, weight: DSWeight.regular, tracking: 0)
    static let code = DSDocumentType(size: 13, lineHeight: 20, weight: DSWeight.regular, tracking: 0)
    /// Wonder color/{light|dark}/border/card (dark aliases border/subtle); MeetColor.borderCard has no dark value.
    static let cardBorder = dynamic(light: "#00000016", dark: "#ffffff15")
    private static func dynamic(light: String, dark: String) -> Color {
        let light = DSColor.nsColor(hex: light), dark = DSColor.nsColor(hex: dark)
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }
}

// MARK: - Markdown (read-only, light)

/// The comment body: paragraphs, lists, quotes, headings and fenced code as blocks; bold,
/// italic, links and inline code through Foundation's inline Markdown. A lighter sibling of
/// the Summary engine: comments are short and many, so no TextKit view per card.
enum DSCommentMarkdown {
    enum Block: Equatable {
        case paragraph(String)
        case heading(String)
        case bullet(String, level: Int)
        case ordered(String, number: String, level: Int)
        case quote(String)
        case code(String)
    }
    static func blocks(_ source: String) -> [Block] {
        var blocks: [Block] = [], paragraph: [String] = [], code: [String]? = nil
        func flush() { if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] } }
        for raw in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            let level = min(3, (raw.prefix { $0 == " " }.count) / 2)
            if trimmed.isEmpty { flush(); continue }
            if let item = listItem(trimmed) {
                flush()
                blocks.append(item.number.map { .ordered(item.text, number: $0, level: level) } ?? .bullet(item.text, level: level))
            } else if trimmed.hasPrefix(">") {
                flush(); blocks.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else if let heading = heading(trimmed) {
                flush(); blocks.append(.heading(heading))
            } else {
                paragraph.append(trimmed)
            }
        }
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        flush()
        return blocks
    }
    private static func listItem(_ line: String) -> (text: String, number: String?)? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) { return (String(line.dropFirst(2)), nil) }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (String(rest.dropFirst(2)), String(digits) + ".")
    }
    private static func heading(_ line: String) -> String? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count), line.dropFirst(hashes.count).hasPrefix(" ") else { return nil }
        return String(line.dropFirst(hashes.count + 1))
    }
    /// Inline Markdown; inline code gets the code font and tint, links the accent colour.
    static func inline(_ text: String) -> AttributedString {
        var value = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                                         failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(text)
        for run in value.runs {
            // Inter is a variable font: SwiftUI does not synthesize bold for it, so emphasis gets its own weight.
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) || intent.contains(.emphasized) {
                let weight = intent.contains(.stronglyEmphasized) ? DSWeight.semibold : DSWeight.regular
                let font = Font(DSTypography.font(size: DSPromiseCommentMetrics.body.size, weight: weight))
                value[run.range].font = intent.contains(.emphasized) ? font.italic() : font
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                value[run.range].font = Font(DSTypography.monoFont(size: DSPromiseCommentMetrics.code.size))
                value[run.range].backgroundColor = DSColor.codeBg.color
            }
            if run.link != nil { value[run.range].foregroundColor = DSColor.textAccent.color }
        }
        return value
    }
    /// Plain text for VoiceOver and tests.
    static func plain(_ text: String) -> String { String(inline(text).characters) }
}

struct DSCommentMarkdownView: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s075) {
            ForEach(Array(DSCommentMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in view(block) }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }
    @ViewBuilder private func view(_ block: DSCommentMarkdown.Block) -> some View {
        switch block {
        case .paragraph(let text): line(text)
        case .heading(let text):
            Text(DSCommentMarkdown.inline(text)).dsDocumentText(DSDocumentType(size: 14, lineHeight: 20, weight: DSWeight.semibold, tracking: 0))
                .foregroundStyle(DSColor.textPrimary.color).fixedSize(horizontal: false, vertical: true)
        case .bullet(let text, let level): item("•", text, level: level)
        case .ordered(let text, let number, let level): item(number, text, level: level)
        case .quote(let text):
            HStack(alignment: .top, spacing: DSSpace.s100) {
                Capsule().fill(DSColor.borderStrong.color).frame(width: 2)
                line(text, color: .textSecondary)
            }.fixedSize(horizontal: false, vertical: true)
        case .code(let text):
            Text(text.isEmpty ? " " : text).font(Font(DSTypography.monoFont(size: DSPromiseCommentMetrics.code.size)))
                .lineSpacing(4).foregroundStyle(DSColor.textBody.color).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DSSpace.s100).padding(.vertical, DSSpace.s075)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DSColor.codeBg.color, in: RoundedRectangle(cornerRadius: DSRadius.xs))
        }
    }
    private func line(_ text: String, color: DSColor = .textBody) -> some View {
        Text(DSCommentMarkdown.inline(text)).dsDocumentText(DSPromiseCommentMetrics.body)
            .foregroundStyle(color.color).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func item(_ marker: String, _ text: String, level: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpace.s075) {
            Text(marker).dsDocumentText(DSPromiseCommentMetrics.body).foregroundStyle(DSColor.textSecondary.color)
                .frame(minWidth: 12, alignment: .trailing)
            line(text)
        }.padding(.leading, CGFloat(level) * DSSpace.s200)
    }
}

// MARK: - Card

/// Avatar 20, author 13 medium, relative time 13 tertiary (exact on hover), «(edited)»,
/// then Reply on hover (top-level comments, as in Linear) and «…».
struct DSPromiseCommentHeader: View {
    let author: String
    let isAgent: Bool
    let ownerInitials: String
    let time: String
    let exactTime: String
    let edited: Bool
    let menu: [DSGlassMenuItem]
    /// Top-level comments: opens the reply field under the thread.
    var reply: (() -> Void)? = nil
    /// The comment is hovered: Reply shows (drawn clear otherwise, so VoiceOver and Tab still reach it).
    var revealed = false
    @State private var moreOpen = false
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            if isAgent { DSPromiseAgentAvatar(size: DSPromiseCommentMetrics.avatar) }
            else { DSPromiseSelfAvatar(initials: ownerInitials, size: DSPromiseCommentMetrics.avatar) }
            Text(author).dsText(.captionStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).fixedSize()
            Text(time + (edited ? " (edited)" : "")).dsText(.caption).foregroundStyle(DSColor.textTertiary.color).lineLimit(1).fixedSize()
                .help(exactTime).accessibilityLabel(time + (edited ? ", edited" : ""))
            Spacer(minLength: 0)
            // The 24 circles keep the 20 pt places, so the header stays 20 high.
            if let reply {
                DSIconButton(label: "Reply", slot: DSPromiseCommentMetrics.more, revealed: revealed, action: reply) {
                    DSLucideIcon(name: "corner-down-left", size: DSSize.iconSm)
                }.dsShellMeasurement("promise-comment-reply-button")
            }
            if !menu.isEmpty {
                DSIconButton(label: "Comment actions", slot: DSPromiseCommentMetrics.more, active: moreOpen, action: { moreOpen.toggle() }) {
                    DSIconView(icon: .actionMore, size: DSSize.iconSm)
                }.dsShellMeasurement("promise-comment-more")
                    .dsGlassMenu(isPresented: $moreOpen, width: DSGlassMenuMetrics.noteWidth, items: menu, label: "Comment actions")
            }
        }.frame(height: DSPromiseCommentMetrics.avatar)
    }
}

/// One comment or reply: header, then the body (or the in-place editor) under the name.
struct DSPromiseCommentItem: View {
    let comment: PromiseComment
    let header: DSPromiseCommentHeader
    var editing: Binding<String>?
    var commitEdit: () -> Void = {}
    var cancelEdit: () -> Void = {}
    @State private var hover = false
    var body: some View {
        VStack(alignment: .leading, spacing: comment.parentID == nil ? DSSpace.s100 : DSSpace.s075) {
            header.revealed(hover)
            Group {
                if let editing {
                    DSInPlaceTextEditor(text: editing, style: DSPromiseCommentMetrics.body, color: .textBody, placeholder: "Leave a comment…",
                                          multiline: true, limit: PromiseCommentLimit.body, accessibilityName: "Edit comment",
                                          commit: commitEdit, cancel: cancelEdit)
                } else {
                    DSCommentMarkdownView(text: comment.body)
                        .accessibilityElement(children: .ignore).accessibilityLabel(DSCommentMarkdown.plain(comment.body))
                }
            }.padding(.leading, DSPromiseCommentMetrics.bodyIndent)
        }.contentShape(Rectangle()).onHover { hover = $0 }
    }
}

extension DSPromiseCommentHeader {
    func revealed(_ value: Bool) -> Self { var copy = self; copy.revealed = value; return copy }
}

/// Card surface: bg/surface (white, #1a1a1b dark), 0.5 border/card, radius/panel 8.
struct DSPromiseCommentSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading)
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSPromiseCommentMetrics.cardBorder, lineWidth: DSBorder.hairline))
    }
}

// MARK: - Fields

/// The composer's and the reply's text: grows with its lines, ⌘Return sends, Return is a new
/// line, Esc leaves the field (and keeps the window open). No box: the card is the field.
struct DSCommentField: View {
    @Binding var text: String
    let placeholder: String
    var accessibilityName = ""
    @Binding var focused: Bool
    var submit: () -> Void
    var body: some View {
        Text(DSInPlaceTextEditor.layoutText(text, placeholder: placeholder))
            .dsDocumentText(DSPromiseCommentMetrics.body)
            .foregroundStyle(DSColor.textTertiary.color.opacity(text.isEmpty ? 1 : 0))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
            .overlay {
                DSCommentTextView(text: $text, focused: $focused, accessibilityName: accessibilityName.isEmpty ? placeholder : accessibilityName,
                                    submit: submit)
            }
    }
}

struct DSCommentTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var accessibilityName: String
    var submit: () -> Void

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
        view.string = text
        view.applyAttributes()
        return view
    }
    func updateNSView(_ view: TextView, context: Context) {
        context.coordinator.parent = self
        if view.string != text, !view.hasMarkedText() {
            view.string = text
            view.applyAttributes()
        }
        // A click on the card or «Reply» asks for the caret.
        if focused, let window = view.window, window.firstResponder !== view {
            DispatchQueue.main.async { [weak view] in
                guard let view, view.window === window, window.firstResponder !== view else { return }
                window.makeFirstResponder(view)
            }
        }
    }
    static func dismantleNSView(_ view: TextView, coordinator: Coordinator) { view.stopMonitoring() }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DSCommentTextView
        init(_ parent: DSCommentTextView) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? TextView else { return }
            sync(view)
        }
        func sync(_ view: TextView) {
            if view.string.count > PromiseCommentLimit.body {
                view.string = String(view.string.prefix(PromiseCommentLimit.body))
            }
            view.applyAttributes()
            if parent.text != view.string { parent.text = view.string }
        }
        /// First responder changes (a click, Tab, Esc, a click elsewhere), not only edits.
        func focusChanged(_ focused: Bool) {
            if parent.focused != focused { parent.focused = focused }
        }
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if textView.hasMarkedText() { return true }
            if DSOpenDialogs.dismissTopmost(in: textView.window) { return true }
            textView.window?.makeFirstResponder(nil)
            return true
        }
        func send(_ view: TextView) {
            sync(view)
            parent.submit()
        }
    }

    final class TextView: NSTextView {
        weak var coordinator: Coordinator?
        private var monitor: Any?
        var attributes: [NSAttributedString.Key: Any] {
            let style = DSPromiseCommentMetrics.body
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = DSInPlaceTextView.TextView.extraLeading(style)
            return [.font: DSTypography.font(size: style.size, weight: style.weight) as NSFont, .kern: style.tracking,
                    .paragraphStyle: paragraph, .foregroundColor: NSColor(DSColor.textBody.color)]
        }
        func applyAttributes() {
            let attributes = attributes
            textContainerInset = NSSize(width: 0, height: DSInPlaceTextView.TextView.extraLeading(DSPromiseCommentMetrics.body) / 2)
            if let storage = textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
            typingAttributes = attributes
            insertionPointColor = NSColor(DSColor.accentDefault.color)
        }
        override var acceptsFirstResponder: Bool { true }
        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { coordinator?.focusChanged(true) }
            return became
        }
        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { coordinator?.focusChanged(false) }
            return resigned
        }
        /// Assistive apps set the text without typing: pass it on as typing does.
        override func setAccessibilityValue(_ value: Any?) {
            super.setAccessibilityValue(value)
            coordinator?.sync(self)
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyAttributes()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            // Esc and ⌘Return reach the field before the window's shortcuts (the promise window closes on Esc).
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, self.window?.firstResponder === self,
                      !self.hasMarkedText(), !DSOpenDialogs.isPresented(in: self.window) else { return event }
                if event.keyCode == 53 { self.window?.makeFirstResponder(nil); return nil }
                if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) { self.coordinator?.send(self); return nil }
                return event
            }
        }
        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// 28 pt circle with an arrow: bg/hover and tertiary while empty, the primary button (hover included) when there is text.
struct DSPromiseCommentSendButton: View {
    let enabled: Bool
    var label = "Send comment"
    let action: () -> Void
    var body: some View {
        DSIconButton(label: label, size: DSPromiseCommentMetrics.send, primary: true, help: label + " (⌘↩)", action: action) {
            DSIconView(icon: .arrowUp, size: DSSize.iconSm)
        }.disabled(!enabled)
    }
}
