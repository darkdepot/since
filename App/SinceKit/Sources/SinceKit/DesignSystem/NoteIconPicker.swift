import SwiftUI

// Approved 8f/8g/8n/8o/8p geometry, independent of the meeting picker.
enum DSIconPickerMetrics {
    static let width: CGFloat = 412, height: CGFloat = 640, contentHeight: CGFloat = 508, iconContentHeight: CGFloat = 456, emptyHeight: CGFloat = 240
    static let colorsHeight: CGFloat = 52, swatch: CGFloat = 22, cell: CGFloat = 28
    static let paletteInset: CGFloat = 14
    static let columns = 14
    static let tileOpacity = 0.25
}
enum NoteIconTab: String, CaseIterable { case icons = "Icons", emojis = "Emojis" }

struct DSNoteIconPicker: View {
    @ObservedObject var recents: RecentIcons
    var cardID: UUID? = nil
    var currentIcon: String? = nil
    var tileColor: NoteTileColor = .gray
    var select: (CardIcon) -> Bool = { _ in true }
    var close: () -> Void = {}
    @State var tab: NoteIconTab = .icons
    @State var query = ""
    @State private var hoveredTab: NoteIconTab?
    @State private var chosenColor: NoteIconColor?
    @StateObject private var colorPanel: NoteIconColorPanel
    @StateObject private var preparation: NoteIconPickerPreparation
    @Environment(\.dsNativeControls) private var nativeControls
    @Environment(\.dsPopoverMaximumHeight) private var maximumHeight
    private var pickerHeight: CGFloat { min(DSIconPickerMetrics.height, maximumHeight) }
    private var bodyHeight: CGFloat { max(0, pickerHeight - DSSize.controlSm - DSSize.controlLg - DSSize.controlMd - 2 * DSSpace.s150 - (tab == .icons ? DSIconPickerMetrics.colorsHeight : 0)) }
    var color: NoteIconColor {
        chosenColor ?? {
            let parts = (currentIcon ?? "").split(separator: ":")
            return parts.count == 3 && parts[0] == "lucide" ? NoteIconColor(rawValue: String(parts[2])) ?? NoteIconColor(tileColor) : NoteIconColor(tileColor)
        }()
    }
    private var panelSelection: NoteIconColorPanelSelection {
        .init(ownerID: cardID, icon: currentIcon, tileColor: tileColor)
    }
    // Keep the complete previous snapshot visible while the next query is prepared.
    private var prepared: NoteIconPickerPreparation.State { preparation.state }

    init(recents: RecentIcons, cardID: UUID? = nil, currentIcon: String? = nil, tileColor: NoteTileColor = .gray,
         select: @escaping (CardIcon) -> Bool = { _ in true }, close: @escaping () -> Void = {},
         tab: NoteIconTab = .icons, query: String = "", preparation: NoteIconPickerPreparation? = nil, colorPanel: NoteIconColorPanel? = nil) {
        self.recents = recents; self.cardID = cardID; self.currentIcon = currentIcon; self.tileColor = tileColor
        self.select = select; self.close = close
        _colorPanel = StateObject(wrappedValue: colorPanel ?? NoteIconColorPanel())
        _tab = State(initialValue: tab); _query = State(initialValue: query)
        _preparation = StateObject(wrappedValue: preparation ?? NoteIconPickerPreparation())
    }
    var body: some View {
        DSPopover(padded: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DSSpace.s050) {
                    ForEach(NoteIconTab.allCases, id: \.self) { item in
                        // The whole tab clicks; hover fills it, using bg/active because bg/hover is invisible on glass.
                        Button { tab = item; query = "" } label: {
                            Text(item.rawValue).dsText(.footnote).foregroundStyle((tab == item || hoveredTab == item ? DSColor.textPrimary : .textSecondary).color)
                                .padding(.horizontal, DSSpace.s100).frame(height: DSSize.controlSm)
                                .background(hoveredTab == item ? DSColor.bgActive.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.sm))
                                .contentShape(Rectangle())
                                .overlay(alignment: .bottom) {
                                    if tab == item { Rectangle().fill(DSColor.accentDefault.color).frame(height: DSBorder.thick).dsShellMeasurement("icon-tab-underline") }
                                }
                        }.buttonStyle(.plain).onHover { hoveredTab = $0 ? item : hoveredTab == item ? nil : hoveredTab }
                            .accessibilityAddTraits(tab == item ? .isSelected : [])
                            .dsShellMeasurement("icon-tab-" + item.rawValue.lowercased())
                    }
                    Spacer(minLength: 0)
                }.padding(.horizontal, DSSpace.s100)
                    .overlay(alignment: .bottom) { rule }
                if tab == .icons { swatches }
                search
                Group {
                    if tab == .icons { iconContent } else { emojiContent }
                }.frame(height: bodyHeight)
                HStack {
                    Button(action: resetIcon) {
                        HStack(spacing: DSSpace.s075) {
                            // Reflect the bundled rotate-cw glyph to render rotate-ccw.
                            Image("lucide-rotate-cw", bundle: .module).resizable().renderingMode(.template)
                                .frame(width: DSSize.iconSm, height: DSSize.iconSm).scaleEffect(x: -1, y: 1)
                                .foregroundStyle(DSColor.textSecondary.color).accessibilityHidden(true)
                            Text("Reset icon")
                        }
                    }.buttonStyle(DSButtonStyle(variant: .secondary, size: .md))
                    Spacer(minLength: 0)
                }.padding(.horizontal, DSIconPickerMetrics.paletteInset).padding(.vertical, DSSpace.s150)
                    .overlay(alignment: .top) { Rectangle().fill(DSColor.borderSubtle.color).frame(height: DSBorder.thin) }
            }
        }.frame(width: DSIconPickerMetrics.width)
            .onExitCommand(perform: close)
            .task { await preparation.prepareEmojis() }
            .task(id: query) { await preparation.updateQuery(query) }
            .task(id: RecentSelection(icons: recents.icons, emojis: recents.emojis)) {
                await preparation.updateRecents(icons: recents.icons, emojis: recents.emojis)
            }
            .onChange(of: panelSelection) { _, _ in chosenColor = nil }
            .onDisappear { preparation.cancel(); colorPanel.close() }
    }
    private var rule: some View { Rectangle().fill(DSColor.borderTertiary.color).frame(height: DSBorder.hairline) }
    private var swatches: some View {
        HStack(spacing: 0) {
            ForEach(NoteTileColor.allCases, id: \.self) { value in
                if value != NoteTileColor.allCases.first { Spacer(minLength: 0) }
                Button {
                    setColor(NoteIconColor(value))
                } label: {
                    Circle().fill(value.color).frame(width: DSIconPickerMetrics.swatch, height: DSIconPickerMetrics.swatch)
                        .overlay {
                            if NoteIconColor(value) == color { NoteIconColorCheckmark(color: NoteIconColor(value)) }
                        }.frame(height: DSSize.controlSm).contentShape(Rectangle())
                }.buttonStyle(.plain).help(value.displayName).accessibilityLabel(value.displayName)
                    .accessibilityAddTraits(NoteIconColor(value) == color ? .isSelected : [])
            }
            Spacer(minLength: 0)
            Rectangle().fill(DSColor.borderStrong.color).frame(width: 1, height: 20)
            Spacer(minLength: 0)
            Button {
                colorPanel.open(initial: color) { setColor($0) }
            } label: {
                CustomIconColorSwatch(color: color.preset == nil ? color : nil)
                    .frame(height: DSSize.controlSm).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Custom").accessibilityLabel("Custom")
                .background(NoteIconColorPanelAnchor(controller: colorPanel, selection: panelSelection).allowsHitTesting(false))
                .accessibilityAddTraits(color.preset == nil ? .isSelected : [])
        }.padding(.horizontal, DSIconPickerMetrics.paletteInset).frame(height: DSIconPickerMetrics.colorsHeight)
            .overlay(alignment: .bottom) { Rectangle().fill(DSColor.borderSubtle.color).frame(height: DSBorder.thin) }
    }
    func setColor(_ value: NoteIconColor) {
        // The retained panel completion carries only the color. The live owner
        // resolves the current glyph when it writes, even before a view refresh.
        if select(.recolorLucide(value, ownerID: cardID)) {
            chosenColor = value
            colorPanel.synchronizeColor(value)
        }
    }
    private var search: some View {
        HStack {
            if nativeControls {
                DSSearchField(query: $query, move: { _ in }, open: {}, close: close,
                    placeholder: tab == .icons ? "Search icons…" : "Search emoji…", kind: .iconPicker)
            } else {
                Text(query.isEmpty ? (tab == .icons ? "Search icons…" : "Search emoji…") : query)
                    .font(Font(DSTypography.font(size: DSType.caption.size, weight: DSWeight.regular))).tracking(-0.13)
                    .foregroundStyle((query.isEmpty ? DSColor.textTertiary : .textPrimary).color)
                Spacer(minLength: 0)
            }
        }.padding(.horizontal, DSIconPickerMetrics.paletteInset).frame(height: DSSize.controlLg)
            .overlay(alignment: .bottom) { rule }
    }
    func resetIcon() {
        guard let currentIcon, !currentIcon.isEmpty else { return }
        if select(.clear) { chosenColor = nil; colorPanel.close(); close() }
    }
    private struct RecentSelection: Hashable { let icons: [String]; let emojis: [String] }
    @ViewBuilder private var iconContent: some View {
        if prepared.icons.isEmpty {
            empty(title: "No icons for “\(prepared.query)”", detail: prepared.iconHint)
        } else {
            NativeIconCollection(iconSections: prepared.iconSections, revision: prepared.revision, currentIcon: currentIcon, color: color) { icon in
                if select(.lucide(icon.name, color: color)) { recents.selectIcon(icon.name); close() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    @ViewBuilder private var emojiContent: some View {
        if let sections = prepared.emojiSections {
            if prepared.emojis?.isEmpty == true {
                empty(title: "No emoji for “\(prepared.query)”", detail: "Try a simpler word, in English or Russian.")
            } else {
                NativeIconCollection(sections: sections, revision: prepared.revision, currentIcon: currentIcon,
                                     atlas: preparation.atlas) { emoji in
                    if select(.emoji(emoji.emoji)) { recents.selectEmoji(emoji.emoji); close() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            DSSpinner().frame(maxWidth: .infinity).frame(height: bodyHeight)
                .accessibilityLabel("Loading emoji")
        }
    }
    private func empty(title: String, detail: String) -> some View {
        VStack(spacing: DSSpace.s050) {
            Text(title).tracking(-0.13).dsText(.footnoteStrong).foregroundStyle(DSColor.textBody.color)
            Text(detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity).frame(height: bodyHeight)
    }
}
