import SwiftUI
import AppKit

/// Search palette geometry.
enum DSSearchMetrics {
    static let width: CGFloat = 640, top: CGFloat = 140, bottom: CGFloat = 40
    static let input: CGFloat = 52, footer: CGFloat = 40, clear: CGFloat = 20
    static let keycap: CGFloat = 18, highlightRadius: CGFloat = 3
    static let shadowRadius: CGFloat = 64, shadowY: CGFloat = 24
    static let resultHeight = DSType.bodyStrong.lineHeight + DSSpace.s025 + DSType.footnote.lineHeight + 2 * DSSpace.s125
}
struct DSSearchInput: View {
    @Binding var query: String
    var clear: () -> Void
    var placeholder = "Search meetings and transcripts"
    var height = DSSearchMetrics.input
    var move: (Int) -> Void = { _ in }
    var open: () -> Void = {}
    var close: () -> Void = {}
    var showsRule = true
    @Environment(\.dsNativeControls) private var nativeControls
    var body: some View {
        HStack(spacing: DSSpace.s150) {
            DSIconView(icon: .actionSearch).foregroundStyle(DSColor.textSecondary.color)
            if nativeControls {
                DSSearchField(query: $query, move: move, open: open, close: close, placeholder: placeholder)
            } else {
                HStack(spacing: DSSpace.s025) {
                    if query.isEmpty { Rectangle().fill(DSColor.textPrimary.color).frame(width: DSBorder.thin, height: DSSize.iconMd) }
                    Text(query.isEmpty ? placeholder : query).dsText(.body)
                        .foregroundStyle((query.isEmpty ? DSColor.textTertiary : .textPrimary).color)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !query.isEmpty {
                DSIconButton(label: "Clear search", slot: DSSearchMetrics.clear, help: "", action: clear) {
                    DSIconView(icon: .actionClose, size: DSSize.iconSm)
                }.focusable(false)
            }
        }.padding(.horizontal, DSSpace.s200).frame(height: height)
            .overlay(alignment: .bottom) { if showsRule { DSSearchRule() } }
    }
}
struct DSSearchField: NSViewRepresentable {
    enum Kind { case search, iconPicker }
    @Binding var query: String
    let move: (Int) -> Void
    let open: () -> Void
    let close: () -> Void
    var placeholder = "Search meetings and transcripts"
    var kind: Kind = .search
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> FocusField {
        let field = FocusField()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.delegate = context.coordinator
        field.setAccessibilityLabel(placeholder)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: FocusField, context: Context) {
        context.coordinator.parent = self
        field.alignToBounds = kind == .iconPicker
        let size = kind == .iconPicker ? DSType.caption.size : DSType.body.size
        field.font = DSTypography.font(size: size, weight: DSWeight.regular) as NSFont
        field.textColor = NSColor(DSColor.textPrimary.color)
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: field.textColor!, .font: field.font!,
                                                       .kern: kind == .iconPicker ? -0.13 : 0]
        if field.currentEditor() == nil || field.stringValue != query {
            field.attributedStringValue = NSAttributedString(string: query, attributes: attributes)
        }
        field.placeholderAttributedString = NSAttributedString(string: placeholder,
            attributes: [.foregroundColor: NSColor(DSColor.textTertiary.color), .font: field.font!,
                         .kern: kind == .iconPicker ? -0.13 : 0])
        configureEditor(field.currentEditor() as? NSTextView, attributes: attributes)
    }
    private func configureEditor(_ editor: NSTextView?, attributes: [NSAttributedString.Key: Any]? = nil) {
        guard kind == .iconPicker, let editor else { return }
        editor.typingAttributes = attributes ?? [.font: DSTypography.font(size: DSType.caption.size, weight: DSWeight.regular) as NSFont,
                                                .foregroundColor: NSColor(DSColor.textPrimary.color), .kern: -0.13]
        editor.insertionPointColor = NSColor(DSColor.accentDefault.color)
    }
    final class FocusField: NSTextField {
        var alignToBounds = false
        private weak var focusedWindow: NSWindow?
        override var alignmentRectInsets: NSEdgeInsets { alignToBounds ? NSEdgeInsetsZero : super.alignmentRectInsets }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Claim the field editor before AppKit can dispatch the first key.
            guard let window, focusedWindow !== window, currentEditor() == nil else { return }
            if window.makeFirstResponder(self) { focusedWindow = window }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DSSearchField
        init(_ parent: DSSearchField) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) {
            parent.configureEditor((notification.object as? NSTextField)?.currentEditor() as? NSTextView)
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.query = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.open()
            case #selector(NSResponder.cancelOperation(_:)): parent.close()
            default: return false
            }
            return true
        }
    }
}
struct DSSearchRule: View {
    var body: some View { Rectangle().fill(DSColor.borderSubtle.color).frame(height: DSBorder.hairline) }
}
struct DSKeycap: View {
    var text: String? = nil
    var icons: [DSIcon] = []
    var body: some View {
        HStack(spacing: DSBorder.thin) {
            if let text { Text(text).dsText(.micro) }
            ForEach(icons, id: \.self) { DSIconView(icon: $0, size: DSSize.iconXs) }
        }.foregroundStyle(DSColor.textSecondary.color).padding(.horizontal, text == nil ? DSSpace.s050 : DSSpace.s075)
            .frame(minWidth: DSSearchMetrics.keycap).frame(height: DSSearchMetrics.keycap)
            .background(DSColor.bgHover.color, in: RoundedRectangle(cornerRadius: DSRadius.sm))
    }
}
struct DSSearchFooter: View {
    var body: some View {
        HStack(spacing: DSSpace.s200) {
            hint("Navigate") { DSKeycap(icons: [.arrowUp, .arrowDown]) }
            hint("Open") { DSKeycap(icons: [.actionEnter]) }
            hint("Close") { DSKeycap(text: "esc") }
            Spacer(minLength: .zero)
        }.padding(.horizontal, DSSpace.s200).frame(height: DSSearchMetrics.footer)
            .overlay(alignment: .top) { DSSearchRule() }
    }
    private func hint<V: View>(_ label: String, @ViewBuilder key: () -> V) -> some View {
        HStack(spacing: DSSpace.s075) {
            key()
            Text(label).dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
        }.accessibilityElement(children: .combine)
    }
}
struct DSSearchCount: View {
    let count: Int
    var body: some View {
        Text(CountFormat.meetings(count)).dsText(.captionStrong)
            .foregroundStyle(DSColor.textSecondary.color)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, DSSpace.s150)
            .padding(.top, DSSpace.s075).padding(.bottom, DSSpace.s025)
    }
}
struct DSSearchHighlightedText: View {
    let value: SearchText
    var title = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { context, size in
            context.withCGContext { SearchTextLine(value: value, title: title, dark: scheme == .dark).draw(in: $0, size: size) }
        }.frame(height: title ? DSType.bodyStrong.lineHeight : DSType.footnote.lineHeight)
            .accessibilityLabel(value.singleLine)
    }
}

struct DSSearchResult: View {
    let result: NoteSearchResult
    let day: String
    let time: String
    var highlighted = false
    var highlight: () -> Void = {}
    var open: () -> Void = {}
    var accessibilityText: String {
        [result.title.singleLine, result.snippet.singleLine, day, time]
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.joined(separator: ", ")
    }
    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: DSSize.rowGap) {
                DSNoteIcon(title: result.title.text, icon: result.icon, tileColor: result.tileColor)
                    .dsShellMeasurement("search-result-icon")
                VStack(alignment: .leading, spacing: DSSpace.s025) {
                    DSSearchHighlightedText(value: result.title, title: true)
                    DSSearchHighlightedText(value: result.snippet)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .dsShellMeasurement("search-result-text")
                VStack(alignment: .trailing, spacing: .zero) {
                    Text(day).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                    Text(time).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                }.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .dsShellMeasurement("search-result-time")
                    .padding(.top, DSSpace.s025)
            }.padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
                .background(highlighted ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).focusable(false).onHover { if $0 { highlight() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, open)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}
struct DSSearchNoResults: View {
    let query: String
    var body: some View {
        Text("No meetings match “\(query)”").dsText(.body).foregroundStyle(DSColor.textSecondary.color)
            .frame(maxWidth: .infinity).padding(.vertical, DSSpace.s600)
    }
}
/// Search opens and closes instantly: ⌘K is a keyboard action used many times a day, and any
/// fade there reads as delay (Raycast and Linear open their palettes with no animation).
struct DSSearchPresentation<Content: View>: View {
    let isPresented: Bool
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack { if isPresented { content() } }
    }
}
/// The modal surface sizes to its content, with only results scrolling in short windows.
struct DSSearchOverlay<Content: View>: View {
    var close: () -> Void
    @ViewBuilder var content: (CGFloat) -> Content
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                DSScrim(action: close)
                content(max(.zero, proxy.size.height - DSSearchMetrics.top - DSSearchMetrics.bottom))
                    .frame(width: DSSearchMetrics.width)
                    .clipShape(RoundedRectangle(cornerRadius: DSRadius.popover))
                    .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
                    // The shadow belongs to the surface shape: on the content it rendered
                    // the scrolling results offscreen on every scroll and highlight frame.
                    .background(RoundedRectangle(cornerRadius: DSRadius.popover).fill(DSColor.bgSurface.color)
                        .shadow(color: DSColor.shadowPopover.color, radius: DSSearchMetrics.shadowRadius, y: DSSearchMetrics.shadowY))
                    .padding(.top, DSSearchMetrics.top)
            }
        }.ignoresSafeArea().accessibilityAddTraits(.isModal)
    }
}
struct DSSearchResults<Content: View>: View {
    let count: Int
    let maxHeight: CGFloat
    let scrollRequest: SearchScrollRequest?
    @ViewBuilder var content: Content
    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: DSSpace.s050) {
                    DSSearchCount(count: count)
                    LazyVStack(spacing: DSSpace.s025) { content }
                }.padding(DSSpace.s100)
            }.frame(height: max(.zero, min(maxHeight, DSSpace.s100 * 2 + DSType.captionStrong.lineHeight + DSSpace.s075 + DSSpace.s025 + DSSpace.s050 + CGFloat(count) * DSSearchMetrics.resultHeight + CGFloat(max(0, count - 1)) * DSSpace.s025)))
                .onChange(of: scrollRequest) { _, request in if let request { reader.scrollTo(request.noteID) } }
        }
    }
}
