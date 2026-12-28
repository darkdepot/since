import SwiftUI
import AppKit

/// Search palette geometry.
enum MeetSearchMetrics {
    static let width: CGFloat = 640, top: CGFloat = 140, bottom: CGFloat = 40
    static let input: CGFloat = 52, footer: CGFloat = 40, clear: CGFloat = 20
    static let keycap: CGFloat = 18, highlightRadius: CGFloat = 3
    static let shadowRadius: CGFloat = 64, shadowY: CGFloat = 24
    static let resultHeight = MeetType.bodyStrong.lineHeight + MeetSpace.s025 + MeetType.footnote.lineHeight + 2 * MeetSpace.s125
}
struct MeetSearchInput: View {
    @Binding var query: String
    var clear: () -> Void
    var placeholder = "Search meetings and transcripts"
    var height = MeetSearchMetrics.input
    var move: (Int) -> Void = { _ in }
    var open: () -> Void = {}
    var close: () -> Void = {}
    var showsRule = true
    @Environment(\.meetNativeControls) private var nativeControls
    var body: some View {
        HStack(spacing: MeetSpace.s150) {
            MeetIconView(icon: .actionSearch).foregroundStyle(MeetColor.textSecondary.color)
            if nativeControls {
                MeetSearchField(query: $query, move: move, open: open, close: close, placeholder: placeholder)
            } else {
                HStack(spacing: MeetSpace.s025) {
                    if query.isEmpty { Rectangle().fill(MeetColor.textPrimary.color).frame(width: MeetBorder.thin, height: MeetSize.iconMd) }
                    Text(query.isEmpty ? placeholder : query).meetText(.body)
                        .foregroundStyle((query.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !query.isEmpty {
                MeetIconButton(label: "Clear search", slot: MeetSearchMetrics.clear, help: "", action: clear) {
                    MeetIconView(icon: .actionClose, size: MeetSize.iconSm)
                }.focusable(false)
            }
        }.padding(.horizontal, MeetSpace.s200).frame(height: height)
            .overlay(alignment: .bottom) { if showsRule { MeetSearchRule() } }
    }
}
struct MeetSearchField: NSViewRepresentable {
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
        let size = kind == .iconPicker ? MeetType.caption.size : MeetType.body.size
        field.font = MeetTypography.font(size: size, weight: MeetWeight.regular) as NSFont
        field.textColor = NSColor(MeetColor.textPrimary.color)
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: field.textColor!, .font: field.font!,
                                                       .kern: kind == .iconPicker ? -0.13 : 0]
        if field.currentEditor() == nil || field.stringValue != query {
            field.attributedStringValue = NSAttributedString(string: query, attributes: attributes)
        }
        field.placeholderAttributedString = NSAttributedString(string: placeholder,
            attributes: [.foregroundColor: NSColor(MeetColor.textTertiary.color), .font: field.font!,
                         .kern: kind == .iconPicker ? -0.13 : 0])
        configureEditor(field.currentEditor() as? NSTextView, attributes: attributes)
    }
    private func configureEditor(_ editor: NSTextView?, attributes: [NSAttributedString.Key: Any]? = nil) {
        guard kind == .iconPicker, let editor else { return }
        editor.typingAttributes = attributes ?? [.font: MeetTypography.font(size: MeetType.caption.size, weight: MeetWeight.regular) as NSFont,
                                                .foregroundColor: NSColor(MeetColor.textPrimary.color), .kern: -0.13]
        editor.insertionPointColor = NSColor(MeetColor.accentDefault.color)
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
        var parent: MeetSearchField
        init(_ parent: MeetSearchField) { self.parent = parent }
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
struct MeetSearchRule: View {
    var body: some View { Rectangle().fill(MeetColor.borderSubtle.color).frame(height: MeetBorder.hairline) }
}
struct MeetKeycap: View {
    var text: String? = nil
    var icons: [MeetIcon] = []
    var body: some View {
        HStack(spacing: MeetBorder.thin) {
            if let text { Text(text).meetText(.micro) }
            ForEach(icons, id: \.self) { MeetIconView(icon: $0, size: MeetSize.iconXs) }
        }.foregroundStyle(MeetColor.textSecondary.color).padding(.horizontal, text == nil ? MeetSpace.s050 : MeetSpace.s075)
            .frame(minWidth: MeetSearchMetrics.keycap).frame(height: MeetSearchMetrics.keycap)
            .background(MeetColor.bgHover.color, in: RoundedRectangle(cornerRadius: MeetRadius.sm))
    }
}
struct MeetSearchFooter: View {
    var body: some View {
        HStack(spacing: MeetSpace.s200) {
            hint("Navigate") { MeetKeycap(icons: [.arrowUp, .arrowDown]) }
            hint("Open") { MeetKeycap(icons: [.actionEnter]) }
            hint("Close") { MeetKeycap(text: "esc") }
            Spacer(minLength: .zero)
        }.padding(.horizontal, MeetSpace.s200).frame(height: MeetSearchMetrics.footer)
            .overlay(alignment: .top) { MeetSearchRule() }
    }
    private func hint<V: View>(_ label: String, @ViewBuilder key: () -> V) -> some View {
        HStack(spacing: MeetSpace.s075) {
            key()
            Text(label).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
        }.accessibilityElement(children: .combine)
    }
}
struct MeetSearchCount: View {
    let count: Int
    var body: some View {
        Text(MeetCount.meetings(count)).meetText(.captionStrong)
            .foregroundStyle(MeetColor.textSecondary.color)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, MeetSpace.s150)
            .padding(.top, MeetSpace.s075).padding(.bottom, MeetSpace.s025)
    }
}
struct MeetSearchHighlightedText: View {
    let value: SearchText
    var title = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { context, size in
            context.withCGContext { SearchTextLine(value: value, title: title, dark: scheme == .dark).draw(in: $0, size: size) }
        }.frame(height: title ? MeetType.bodyStrong.lineHeight : MeetType.footnote.lineHeight)
            .accessibilityLabel(value.singleLine)
    }
}

struct MeetSearchResult: View {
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
            HStack(alignment: .top, spacing: MeetSize.rowGap) {
                MeetNoteIcon(title: result.title.text, icon: result.icon, tileColor: result.tileColor)
                    .meetShellMeasurement("search-result-icon")
                VStack(alignment: .leading, spacing: MeetSpace.s025) {
                    MeetSearchHighlightedText(value: result.title, title: true)
                    MeetSearchHighlightedText(value: result.snippet)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .meetShellMeasurement("search-result-text")
                VStack(alignment: .trailing, spacing: .zero) {
                    Text(day).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    Text(time).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                }.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .meetShellMeasurement("search-result-time")
                    .padding(.top, MeetSpace.s025)
            }.padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s125)
                .background(highlighted ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).focusable(false).onHover { if $0 { highlight() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, open)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
    }
}
struct MeetSearchNoResults: View {
    let query: String
    var body: some View {
        Text("No meetings match “\(query)”").meetText(.body).foregroundStyle(MeetColor.textSecondary.color)
            .frame(maxWidth: .infinity).padding(.vertical, MeetSpace.s600)
    }
}
/// Search opens and closes instantly: ⌘K is a keyboard action used many times a day, and any
/// fade there reads as delay (Raycast and Linear open their palettes with no animation).
struct MeetSearchPresentation<Content: View>: View {
    let isPresented: Bool
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack { if isPresented { content() } }
    }
}
/// The modal surface sizes to its content, with only results scrolling in short windows.
struct MeetSearchOverlay<Content: View>: View {
    var close: () -> Void
    @ViewBuilder var content: (CGFloat) -> Content
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                MeetScrim(action: close)
                content(max(.zero, proxy.size.height - MeetSearchMetrics.top - MeetSearchMetrics.bottom))
                    .frame(width: MeetSearchMetrics.width)
                    .clipShape(RoundedRectangle(cornerRadius: MeetRadius.popover))
                    .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
                    // The shadow belongs to the surface shape: on the content it rendered
                    // the scrolling results offscreen on every scroll and highlight frame.
                    .background(RoundedRectangle(cornerRadius: MeetRadius.popover).fill(MeetColor.bgSurface.color)
                        .shadow(color: MeetColor.shadowPopover.color, radius: MeetSearchMetrics.shadowRadius, y: MeetSearchMetrics.shadowY))
                    .padding(.top, MeetSearchMetrics.top)
            }
        }.ignoresSafeArea().accessibilityAddTraits(.isModal)
    }
}
struct MeetSearchResults<Content: View>: View {
    let count: Int
    let maxHeight: CGFloat
    let scrollRequest: SearchScrollRequest?
    @ViewBuilder var content: Content
    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: MeetSpace.s050) {
                    MeetSearchCount(count: count)
                    LazyVStack(spacing: MeetSpace.s025) { content }
                }.padding(MeetSpace.s100)
            }.frame(height: max(.zero, min(maxHeight, MeetSpace.s100 * 2 + MeetType.captionStrong.lineHeight + MeetSpace.s075 + MeetSpace.s025 + MeetSpace.s050 + CGFloat(count) * MeetSearchMetrics.resultHeight + CGFloat(max(0, count - 1)) * MeetSpace.s025)))
                .onChange(of: scrollRequest) { _, request in if let request { reader.scrollTo(request.noteID) } }
        }
    }
}
