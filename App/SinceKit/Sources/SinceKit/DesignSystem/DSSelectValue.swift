import SwiftUI

enum DSSelectMetrics {
    static let menuWidth: CGFloat = 160
    static let timeZoneWidth: CGFloat = 320
    static let maximumMenuHeight: CGFloat = 320
}

/// Settings choice control: no checkmark or reserved icon column in its menu.
struct DSSelectValue: View {
    @Binding var selection: String
    let options: [TimeZoneOption]
    let label: String
    var menuWidth = DSSelectMetrics.menuWidth
    var maxWidth: CGFloat? = DSSelectMetrics.timeZoneWidth
    @State private var open = false
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dsPreviewState) private var preview
    private var title: String { options.first { $0.id == selection }?.title ?? "Unavailable" }
    private var isDisabled: Bool { !enabled || options.isEmpty || preview == .disabled }
    var body: some View {
        let active = !isDisabled && (open || hover || preview == .hover || preview == .open)
        let control = Button { if !isDisabled { open.toggle() } } label: {
            HStack(spacing: DSSpace.s075) {
                Text(title).dsText(.footnote).foregroundStyle(DSColor.textPrimary.color)
                    .lineLimit(1).truncationMode(.middle)
                DSIconView(icon: .chevronsUpDown, size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
            }.padding(.leading, DSSpace.s150).padding(.trailing, DSSpace.s125).frame(height: DSSize.controlMd)
                .background((active ? DSColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder((active ? DSColor.borderTertiary : .borderStrong).color, lineWidth: DSBorder.hairline))
                .opacity(isDisabled ? DSMotion.disabledOpacity : 1)
        }.buttonStyle(.plain).disabled(isDisabled).dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(!isDisabled && focus)
            .accessibilityLabel(label).accessibilityValue(title).help(title)
            .dsPopover(isPresented: Binding(get: { open && !isDisabled }, set: { open = $0 && !isDisabled }), alignment: .trailing) {
                DSSettingsSelectMenu(selection: $selection, options: options, width: menuWidth) { open = false }
            }
            .onChange(of: isDisabled) { _, disabled in if disabled { open = false } }
        if let maxWidth { DSMaxWidthLayout(limit: maxWidth) { control } }
        else { control }
    }
}

private struct DSMaxWidthLayout: Layout {
    let limit: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let cap = proposal.width.map { min($0, limit) } ?? limit
        return subviews[0].sizeThatFits(ProposedViewSize(width: cap, height: proposal.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct DSSettingsSelectMenu: View {
    @Binding var selection: String
    let options: [TimeZoneOption]
    let width: CGFloat
    var dismiss: () -> Void
    @StateObject private var picker = DSPickerController()
    /// Last scroll offset, kept out of view state so scrolling never re-renders the menu.
    @State private var scrolled = ScrollOffset()
    private static let pitch = DSSize.controlMd + DSSpace.s025
    private var height: CGFloat {
        min(DSSelectMetrics.maximumMenuHeight,
            CGFloat(options.count) * DSSize.controlMd + CGFloat(max(0, options.count - 1)) * DSSpace.s025)
    }
    private final class ScrollOffset { var y: CGFloat = 0 }
    /// `scrollTo(_, anchor: nil)` in this lazy list may jump the wrong way, so the
    /// edge is chosen here from the uniform row pitch: scroll only when the row is cut off.
    private func reveal(_ request: DSPickerController.ScrollRequest, with proxy: ScrollViewProxy) {
        if let anchor = request.anchor { proxy.scrollTo(request.id, anchor: anchor); return }
        guard let index = options.firstIndex(where: { AnyHashable($0.id) == request.id }) else { return }
        let top = CGFloat(index) * Self.pitch
        if top < scrolled.y { proxy.scrollTo(request.id, anchor: .top) }
        else if top + DSSize.controlMd > scrolled.y + height { proxy.scrollTo(request.id, anchor: .bottom) }
    }
    var body: some View {
        let entries = options.map { option in
            DSPickerEntry(option.id) { selection = option.id; dismiss() }
        }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: selection, filter: "")
        DSPopover {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: DSSpace.s025) {
                        ForEach(options) { option in
                            DSPresetItem(title: option.title, active: selection == option.id,
                                           highlighted: active == AnyHashable(option.id),
                                           onHighlight: { picker.hover(option.id) }) {
                                selection = option.id
                                dismiss()
                            }.id(option.id)
                        }
                    }
                }.frame(height: height)
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
                        scrolled.y = y
                    }
                    .onAppear { proxy.scrollTo(active ?? AnyHashable(selection), anchor: .center) }
                    .onChange(of: picker.scrollRequest) { _, request in
                        if let request { reveal(request, with: proxy) }
                    }
            }
        }.frame(width: width)
            .dsPicker(picker, entries: entries, initial: selection, dismiss: dismiss)
    }
}
