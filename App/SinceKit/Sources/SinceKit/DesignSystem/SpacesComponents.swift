import AppKit
import SwiftUI

// Spaces UI components.

enum DSSpacesMetrics {
    static let headerGlyph: CGFloat = 32
    static let menuWidth: CGFloat = 272
    static let inboxList: CGFloat = 380
    static let inboxBody: CGFloat = 640
    static let inboxBodyInset: CGFloat = DSSpace.s200
    static let sheetWidth: CGFloat = 560
    static let sheetTop: CGFloat = 180
    static let sheetTile: CGFloat = 36
    static let resourceWidth: CGFloat = 340
    static let deleteWidth: CGFloat = 380
    static let labelHeight: CGFloat = 24
    static let propertyLabel: CGFloat = 96
}

private struct DSSpacesKey: EnvironmentKey { static let defaultValue: SpacesModel? = nil }
extension EnvironmentValues {
    /// The window's Spaces model: feed labels and the Space properties read it in their own bodies.
    var dsSpaces: SpacesModel? {
        get { self[DSSpacesKey.self] }
        set { self[DSSpacesKey.self] = newValue }
    }
}

// MARK: - Glyphs

/// A space's icon bare in its color (sidebar 16, crumbs 14, header 32), as the note icon:
/// Lucide in the space color or an emoji. A space without an icon (an agent may create one)
/// shows Lucide `box`, the New space default, never a letter.
struct DSSpaceGlyph: View {
    let space: SpaceRecord
    var size: CGFloat = DSSize.iconMd
    static let defaultIcon = "box"
    var body: some View {
        let appearance = NoteIconAppearance(title: space.name, icon: space.noteIcon, tileColor: space.tileColor)
        Group {
            switch appearance.glyph {
            case .lucide(let name): DSLucideIcon(name: name, size: size).foregroundStyle(appearance.color.color)
            case .emoji(let value): Text(value).font(.system(size: size * 0.9)).fixedSize()
            case .letter, .calendar: DSLucideIcon(name: DSSpaceGlyph.defaultIcon, size: size).foregroundStyle(appearance.color.color)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// «No space» mark: a dashed circle, as an empty Linear property.
struct DSNoSpaceGlyph: View {
    var size: CGFloat = 12
    var body: some View {
        Circle().strokeBorder(style: StrokeStyle(lineWidth: DSBorder.thin, dash: [2, 2]))
            .foregroundStyle(DSColor.textSecondary.color).frame(width: size, height: size)
            .frame(width: DSSize.iconMd, height: DSSize.iconMd).accessibilityHidden(true)
    }
}

/// Lucide `chevron-down` (the bundle has only `chevron-right`).
struct DSChevronDown: View {
    var size: CGFloat = DSSize.iconSm
    var body: some View {
        DSIconView(icon: .chevronRight, size: size).rotationEffect(.degrees(90)).accessibilityHidden(true)
    }
}

/// Lucide `list-filter` (three shrinking lines), outside the bundled set.
struct DSFilterGlyph: View {
    var size: CGFloat = DSSize.iconMd
    var body: some View {
        Canvas { context, canvas in
            let unit = canvas.width / 24
            var path = Path()
            for (y, x0, x1) in [(6.0, 3.0, 21.0), (12, 7, 17), (18, 10, 14)] {
                path.move(to: CGPoint(x: x0 * unit, y: y * unit)); path.addLine(to: CGPoint(x: x1 * unit, y: y * unit))
            }
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 2 * unit, lineCap: .round))
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// Linear-style label: 24 pill, 0.5 border, the space glyph and a 12 gray name.
struct DSSpaceLabel: View {
    let space: SpaceRecord
    var body: some View {
        HStack(spacing: DSSpace.s075) {
            DSSpaceGlyph(space: space, size: DSSize.iconXs)
            Text(space.name).dsDocumentText(DSPromisesMetrics.chipText).foregroundStyle(DSColor.textSecondary.color).lineLimit(1)
        }.padding(.horizontal, DSSpace.s100).frame(height: DSSpacesMetrics.labelHeight)
            .overlay(Capsule().strokeBorder(DSColor.borderStrong.color, lineWidth: DSBorder.hairline))
            .accessibilityElement(children: .ignore).accessibilityLabel("Space " + space.name)
            .dsShellMeasurement("space-label")
    }
}

/// The feed row's space label. Reads the Spaces model in its own body, so a Spaces
/// write redraws the labels and not the feed sections.
struct DSSpaceFeedLabel: View {
    let spaces: SpacesModel
    let cardID: UUID
    var body: some View {
        if let space = spaces.space(forCard: cardID) { DSSpaceLabel(space: space) }
    }
}

// MARK: - Picker

/// Space picker: filter, spaces with their glyphs (the current one tinted; the
/// agent's suggestion leads with a caption but is not tinted), then «Keep in Inbox»
/// or «No space». Meetings never get «No space»; a person may.
struct DSSpaceMenu: View {
    private enum RowID: Hashable { case space(UUID), clear }
    let spaces: [SpaceRecord]
    var selected: UUID?
    var suggested: UUID? = nil
    /// The trailing row: «Keep in Inbox» in Inbox, «No space» elsewhere; nil leaves it out.
    var clearTitle: String? = nil
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    private var shown: [SpaceRecord] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = text.isEmpty ? spaces : spaces.filter { $0.name.localizedCaseInsensitiveContains(text) }
        // The suggestion leads, as the current company does.
        return list.filter { $0.id == suggested } + list.filter { $0.id != suggested }
    }
    var body: some View {
        let shown = shown
        let showsClear = clearTitle != nil && query.isEmpty
        // «No space» is tinted as current when nothing is chosen, so it starts highlighted.
        let initial = selected.map { AnyHashable(RowID.space($0)) } ?? (clearTitle == "No space" ? AnyHashable(RowID.clear) : nil)
        let entries = shown.map { space in DSPickerEntry(RowID.space(space.id)) { choose(space.id) } }
            + (showsClear ? [DSPickerEntry(RowID.clear) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("space", hasValue: selected != nil))
            DSPickerList(picker: picker) {
                ForEach(shown) { space in
                    let id = RowID.space(space.id)
                    DSPickerRow(title: space.name, detail: space.id == suggested ? "Suggested" : nil, selected: space.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        DSSpaceGlyph(space: space)
                    } action: { choose(space.id) }.id(id)
                }
                if shown.isEmpty { DSPickerEmptyRow(text: spaces.isEmpty ? "No spaces yet" : "No results") }
            }
            if let clearTitle, query.isEmpty {
                if !spaces.isEmpty { DSPickerSeparator() }
                DSPickerRow(title: clearTitle, selected: clearTitle == "No space" && selected == nil,
                              highlighted: active == AnyHashable(RowID.clear), onHighlight: { picker.hover(RowID.clear) },
                              secondary: clearTitle == "No space") {
                    if clearTitle == "No space" { DSDashedGlyph(circle: true) }
                    else { DSLucideIcon(name: "inbox", size: DSSize.iconMd).foregroundStyle(DSColor.textSecondary.color) }
                } action: { choose(nil) }
            }
        }.modifier(DSPickerSheet(width: DSSpacesMetrics.menuWidth, label: "Space"))
            .dsPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Settings › Calendars: the space a calendar's new meetings go to.
struct DSSpaceSelect: View {
    let spaces: [SpaceRecord]
    let selected: SpaceRecord?
    let calendar: String
    var choose: (UUID?) -> Void
    @State private var open = false
    @State private var hover = false
    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: DSSpace.s075) {
                if let selected { DSSpaceGlyph(space: selected, size: DSSize.iconSm) }
                Text(selected?.name ?? "No space").dsText(.caption).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
                DSChevronDown(size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
            }.padding(.leading, DSSpace.s125).padding(.trailing, DSSpace.s100).frame(height: DSSize.controlXs + DSSpace.s050)
                .background((open || hover ? DSColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder((open || hover ? DSColor.borderTertiary : .borderStrong).color, lineWidth: DSBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).dsHover($hover)
            .accessibilityLabel("Space for " + calendar).accessibilityValue(selected?.name ?? "No space")
            .dsPopover(isPresented: $open, alignment: .trailing, constrainToWindow: true) {
                DSSpaceMenu(spaces: spaces, selected: selected?.id, clearTitle: "No space") { id in open = false; choose(id) }
            }
            .dsShellMeasurement("calendar-space-select")
    }
}

/// The meeting's Space row on top of Properties; the value opens the picker.
struct DSNoteSpaceProperty: View {
    let spaces: SpacesModel
    let cardID: UUID
    @State private var open = false
    var body: some View {
        let space = spaces.space(forCard: cardID)
        DSProperty(label: "Space", spokenValue: space?.name ?? "No space", hint: "Move to another space", open: $open) {
            Group {
                if let space { DSSpaceGlyph(space: space, size: DSNoteSidebarMetrics.icon) } else { DSNoSpaceGlyph() }
            }.frame(width: DSNoteSidebarMetrics.icon, height: DSNoteSidebarMetrics.icon)
            Text(space?.name ?? "No space").dsText(.footnote)
                .foregroundStyle((space == nil ? DSColor.textTertiary : .textBody).color).lineLimit(1)
        } picker: {
            // No «Move to Inbox» here: a placed card changes space; only the Inbox keeps a card out.
            DSSpaceMenu(spaces: spaces.spaces, selected: space?.id, suggested: space == nil ? spaces.proposal(forCard: cardID)?.space.id : nil) { id in
                open = false
                if let id { spaces.move(card: cardID, to: id) }
            }
        }.dsShellMeasurement("sidebar-space")
        // A refused move says why under the row.
        DSInlineError(message: spaces.error(for: .item(cardID)), style: .caption)
            .padding(.horizontal, DSSpace.s150).padding(.bottom, DSSpace.s050)
    }
}

/// The person's Space in Properties (owner or agent sets it, else derived).
struct DSPersonSpaceProperty: View {
    let spaces: SpacesModel
    let personID: UUID
    @State private var open = false
    var body: some View {
        let space = spaces.space(forPerson: personID)
        DSProperty(label: "Space", spokenValue: space?.name ?? "No space", open: $open) {
            if let space {
                HStack(spacing: DSSpace.s075) {
                    DSSpaceGlyph(space: space)
                    Text(space.name).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                }
            } else { DSPersonEmptyValue(title: "Add space") { DSNoSpaceGlyph() } }
        } picker: {
            DSSpaceMenu(spaces: spaces.spaces, selected: space?.id, clearTitle: "No space") { id in
                open = false; spaces.setSpace(id, forPerson: personID)
            }
        }.dsShellMeasurement("person-space")
        // A refused change says why under the row.
        DSInlineError(message: spaces.error(for: .person(personID)), style: .caption)
    }
}

// MARK: - Space page parts

/// Space page top bar: «glyph Name», the More menu (Rename, Delete space…) and the panel toggle.
struct DSSpaceTopBar: View {
    let space: SpaceRecord
    var collapsed = false
    var fullScreen = false
    var rename: () -> Void = {}
    var delete: () -> Void = {}
    @AppStorage(DSNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var moreOpen = false
    var body: some View {
        DSPageBar(id: "space-top-bar", collapsed: collapsed, fullScreen: fullScreen) {
            HStack(spacing: DSSpace.s075) {
                DSSpaceGlyph(space: space, size: DSSize.iconSm)
                Text(space.name).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
            }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                .accessibilityElement(children: .combine).dsShellMeasurement("space-crumb")
        } trailing: {
            DSButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("Space actions")
                .dsGlassMenu(isPresented: $moreOpen, width: DSGlassMenuMetrics.noteWidth, items: [
                    DSGlassMenuItem(id: "space-rename", title: "Rename", icon: .pencil, action: rename),
                    DSGlassMenuItem(id: "space-delete", title: "Delete space…", icon: .trash2, action: delete)
                ], label: "Space actions")
            DSNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Space Resources row: favicon (or built-in brand mark) and the title; «✕» on hover removes it.
struct DSResourceRow: View {
    let resource: SpaceResource
    var edit: () -> Void = {}
    var remove: () -> Void = {}
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @State private var hover = false
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        let lit = hover || preview == .hover
        // The row's button takes the whole lit row; «✕» is its own button drawn over it.
        Button {
            if let url = URL(string: resource.url) { open(url) }
        } label: {
            HStack(spacing: DSSpace.s100) {
                Group {
                    if let url = URL(string: resource.url) { DSLinkIconView(url: url) }
                    else { DSIconView(icon: .link, size: DSSize.iconMd) }
                }.frame(width: DSSize.iconMd, height: DSSize.iconMd)
                Text(resource.displayTitle).dsText(.footnote).foregroundStyle((lit ? DSColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if lit { Color.clear.frame(width: DSSize.controlXs) }
            }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
                .dsCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).help(resource.url).accessibilityLabel(resource.displayTitle).accessibilityHint("Open link")
            .overlay(alignment: .trailing) {
                if lit {
                    DSIconButton(label: "Remove " + resource.displayTitle, backdrop: .raised, help: "Remove", action: remove) {
                        DSIconView(icon: .actionClose, size: DSSize.iconSm)
                    }.dsShellMeasurement("space-resource-remove").padding(.trailing, DSSpace.s150)
                }
            }
            .dsHover($hover)
            .contextMenu {
                Button("Edit resource…", action: edit)
                Button("Remove", role: .destructive, action: remove)
            }
            .accessibilityAction(named: "Remove", remove)
            .dsShellMeasurement("space-resource-row")
    }
}

/// «+ Add resource» / «+ Add person» row of an empty card.
struct DSSidebarAddRow: View {
    let title: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                DSLucideIcon(name: "plus", size: DSSize.iconSm).frame(width: DSSize.iconMd, height: DSSize.iconMd)
                Text(title).dsText(.footnote)
                Spacer(minLength: 0)
            }.foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
                .padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
                .dsCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover).accessibilityLabel(title)
            .dsShellMeasurement("sidebar-add-row")
    }
}

/// Card header with a count and a trailing «+» (Resources 3 +, People 3 +).
struct DSSpaceCardHeader: View {
    let title: String
    var count: Int? = nil
    var add: (() -> Void)? = nil
    var addLabel = "Add"
    var body: some View {
        HStack(spacing: DSSpace.s075) {
            Text(title).dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
            if let count, count > 0 { Text("\(count)").dsText(.footnote).foregroundStyle(DSColor.textTertiary.color) }
            Spacer(minLength: 0)
            if let add {
                DSIconButton(label: addLabel, help: "", action: add) { DSLucideIcon(name: "plus", size: DSSize.iconMd) }
            }
        }.padding(.leading, DSSpace.s150).padding(.trailing, DSSpace.s100).frame(height: DSNoteSidebarMetrics.row)
            .accessibilityElement(children: .contain)
    }
}

/// People card row: avatar 28, name and role, the space's meeting count.
/// `remove` only for an explicit member: a derived one follows their meetings.
struct DSSpacePersonRow: View {
    let row: CompanyPersonRow
    var open: () -> Void = {}
    var remove: (() -> Void)? = nil
    var body: some View {
        if let remove {
            DSCompanyPersonRow(row: row, action: open)
                .contextMenu { Button("Remove from space", role: .destructive, action: remove) }
                .accessibilityAction(named: "Remove from space", remove)
        } else {
            DSCompanyPersonRow(row: row, action: open)
        }
    }
}

/// Add person picker: search over people not yet in the space.
struct DSSpacePersonMenu: View {
    let people: [Person]
    var choose: (UUID) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    private var shown: [Person] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = text.isEmpty ? people : people.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.contactEmail?.localizedCaseInsensitiveContains(text) == true }
        return Array(list.prefix(50))
    }
    var body: some View {
        let shown = shown
        let entries = shown.map { person in DSPickerEntry(person.id) { choose(person.id) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: nil, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            DSPickerSearch(query: $query, prompt: "Add person…")
            DSPickerList(picker: picker) {
                ForEach(shown) { person in
                    DSPickerRow(title: person.displayName, detail: person.role,
                                  highlighted: active == AnyHashable(person.id),
                                  onHighlight: { picker.hover(person.id) }) {
                        DSPersonAvatar(person: person, size: DSSize.iconLg)
                    } action: { choose(person.id) }.id(person.id)
                }
                if shown.isEmpty { DSPickerEmptyRow(text: people.isEmpty ? "Everyone is already here" : "No results") }
            }
        }.modifier(DSPickerSheet(width: DSSpacesMetrics.menuWidth, label: "Add person"))
            .dsPicker(picker, entries: entries, filter: query)
    }
}

// MARK: - Add resource

/// «Add resource»: the link with its site icon, an optional title, Cancel and Add.
struct DSResourceEditor: View {
    @ObservedObject var editor: NoteLinkEditor
    var editing = false
    var save: (_ url: String, _ title: String) throws -> Void
    var cancel: () -> Void
    @State private var error: String?
    @State private var submitter = LinkPopoverSubmitter()
    private enum Field { case url, title }
    @FocusState private var focused: Field?
    @Environment(\.dsNativeControls) private var nativeControls
    init(editor: NoteLinkEditor, editing: Bool = false, save: @escaping (String, String) throws -> Void, cancel: @escaping () -> Void) {
        self.editor = editor; self.editing = editing; self.save = save; self.cancel = cancel
    }
    init(url: String = "", title: String = "", editing: Bool = false, save: @escaping (String, String) throws -> Void, cancel: @escaping () -> Void) {
        self.init(editor: NoteLinkEditor(linkID: editing ? UUID() : nil, url: url, title: title), editing: editing, save: save, cancel: cancel)
    }
    private var link: URL? { (try? NormalizedNoteLink.normalize(editor.url, title: editor.title)).flatMap { URL(string: $0.url) } }
    private var canSubmit: Bool { !editor.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s125) {
            Text(editing ? "Edit resource" : "Add resource").dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
                .padding(.horizontal, DSSpace.s050)
            field(text: $editor.url, placeholder: "Paste a link", kind: .url)
            field(text: $editor.title, placeholder: "Title", kind: .title)
            DSInlineError(message: error, style: .caption).padding(.horizontal, DSSpace.s050)
            HStack(spacing: DSSpace.s100) {
                Spacer(minLength: 0)
                DSButton(title: "Cancel", variant: .secondary, action: cancel).keyboardShortcut(.cancelAction)
                // Any typed link can be submitted: a refused one (javascript:, say) says why.
                DSButton(title: editing ? "Save" : "Add", variant: .primary, action: performSubmit)
                    .disabled(!canSubmit).keyboardShortcut(.defaultAction)
            }.padding(.top, DSSpace.s050)
        }.frame(width: DSSpacesMetrics.resourceWidth - 2 * DSSpace.s150, alignment: .leading).padding(DSSpace.s150)
            .background(DSColor.glassSheet.color, in: RoundedRectangle(cornerRadius: DSRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.popover).strokeBorder(DSColor.borderTertiary.color, lineWidth: DSBorder.hairline))
            .compositingGroup()
            .shadow(color: DSColor.shadowPopover.color, radius: DSLayout.shadowRadius, y: DSLayout.shadowY)
            .environment(\.dsSurface, .glassSheet)
            .dsLinkSubmit(using: submitter, enabled: canSubmit, action: submit)
            .onAppear { focused = .url }.onExitCommand(perform: cancel)
            .onChange(of: editor.url) { _, _ in error = nil }
            .onChange(of: editor.title) { _, value in error = nil; if value.count > SpaceFieldLimit.resourceTitle { editor.title = value.dsCapped(SpaceFieldLimit.resourceTitle) } }
            .accessibilityElement(children: .contain).accessibilityLabel(editing ? "Edit resource" : "Add resource")
    }
    private func performSubmit() {
        submitter.submit(enabled: canSubmit, action: submit)
    }
    private func submit() {
        do { try save(editor.url, editor.title); error = nil } catch { self.error = error.localizedDescription }
    }
    private func field(text: Binding<String>, placeholder: String, kind: Field) -> some View {
        let active = focused == kind || (!nativeControls && kind == .url)
        return HStack(spacing: DSSpace.s100) {
            if kind == .url {
                Group {
                    if let link { DSLinkIconView(url: link) } else { DSIconView(icon: .link, size: DSSize.iconMd).foregroundStyle(DSColor.textTertiary.color) }
                }.frame(width: DSSize.iconMd, height: DSSize.iconMd)
            }
            if nativeControls {
                TextField("", text: text, prompt: Text(placeholder).foregroundColor(DSColor.textTertiary.color))
                    .textFieldStyle(.plain).dsText(.footnote).foregroundStyle(DSColor.textPrimary.color)
                    .focused($focused, equals: kind).accessibilityLabel(kind == .url ? "Link" : "Title")
            } else {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue).dsText(.footnote)
                    .foregroundStyle((text.wrappedValue.isEmpty ? DSColor.textTertiary : .textPrimary).color)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            }
            if kind == .title { Text("Optional").dsText(.caption).foregroundStyle(DSColor.textTertiary.color) }
        }.padding(.horizontal, DSSpace.s150).frame(maxWidth: .infinity).frame(height: DSSize.controlLg)
            .background(DSColor.bgSurface.color, in: Capsule())
            .overlay(Capsule().strokeBorder((active ? DSColor.focusRing : .borderStrong).color, lineWidth: active ? DSBorder.focus : DSBorder.hairline))
    }
}

// MARK: - Dialogs

/// New space: icon, name and description; Cancel and Create space.
struct DSNewSpaceSheet: View {
    @Bindable var spaces: SpacesModel
    /// The draft a leaving sheet keeps showing after Cancel or Create.
    var last: SpaceDraft?
    @State private var iconOpen = false
    @StateObject private var recents: RecentIcons
    init(spaces: SpacesModel, last: SpaceDraft? = nil) {
        self.spaces = spaces
        self.last = last
        _recents = StateObject(wrappedValue: RecentIcons(defaults: spaces.defaults))
    }
    private enum Field { case name, description }
    @FocusState private var focused: Field?
    @Environment(\.dsNativeControls) private var nativeControls
    var body: some View {
        let draft = spaces.draft ?? last ?? SpaceDraft()
        let preview = SpaceRecord.draft(name: draft.name.isEmpty ? "Space" : draft.name, icon: draft.icon, color: draft.isLucide ? draft.color ?? "" : "")
        DSCreateModal(width: DSSpacesMetrics.sheetWidth, top: DSSpacesMetrics.sheetTop, label: "New space", primaryTitle: "Create space",
                        canSubmit: draft.canCreate,
                        submitHelp: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a name" : draft.canCreate ? "" : "Shorten the text to fit",
                        dismiss: spaces.cancelNewSpace, submit: { spaces.createSpace() }) {
            DSCreateModalTitle(title: "New space")
        } fields: {
            Button { iconOpen.toggle() } label: {
                DSSpaceGlyph(space: preview, size: DSSize.iconLg)
                    .frame(width: DSSpacesMetrics.sheetTile, height: DSSpacesMetrics.sheetTile)
                    .background(NoteIconAppearance(title: preview.name, icon: preview.noteIcon, tileColor: preview.tileColor).color.color
                        .opacity(DSIconPickerMetrics.tileOpacity), in: RoundedRectangle(cornerRadius: DSRadius.item))
            }.buttonStyle(.plain).accessibilityLabel("Choose icon").padding(.bottom, DSSpace.s050)
                .dsPopover(isPresented: $iconOpen, constrainToWindow: true) {
                    DSNoteIconPicker(recents: recents, currentIcon: preview.noteIcon, tileColor: preview.tileColor, select: { icon in
                        apply(icon); return true
                    }, close: { iconOpen = false })
                }
            text(binding(\.name), placeholder: "Space name", style: DSPromisesMetrics.composerTitle, field: .name)
            DSLimitCaption(count: draft.name.count, limit: SpaceFieldLimit.name)
            text(binding(\.description), placeholder: "Add a description…", style: DSType.docBody, field: .description)
            DSLimitCaption(count: draft.description.count, limit: SpaceFieldLimit.description)
            // Only the sheet's own error: the space page behind it shows its own.
            DSInlineError(message: spaces.error(for: .newSpace), style: .caption)
        } options: {
            EmptyView()
        }
    }
    private func binding(_ key: WritableKeyPath<SpaceDraft, String>) -> Binding<String> {
        // Through the model: a stale error goes as soon as the text changes.
        Binding(get: { (spaces.draft ?? last)?[keyPath: key] ?? "" }, set: { value in spaces.editDraft { $0[keyPath: key] = value } })
    }
    private func apply(_ icon: CardIcon) {
        switch icon {
        case .lucide(let name, let color): spaces.draft?.icon = name; if let color { spaces.draft?.color = color.rawValue }
        case .recolorLucide(let color, _): spaces.draft?.color = color.rawValue
        case .emoji(let glyph): spaces.draft?.icon = glyph
        case .clear: spaces.draft?.icon = ""
        }
    }
    @ViewBuilder private func text(_ value: Binding<String>, placeholder: String, style: DSDocumentType, field: Field) -> some View {
        if nativeControls {
            TextField("", text: value, prompt: Text(placeholder).foregroundColor(DSColor.textTertiary.color))
                .textFieldStyle(.plain).dsDocumentText(style).foregroundStyle(DSColor.textPrimary.color)
                .focused($focused, equals: field).onSubmit { if field == .name { focused = .description } else { spaces.createSpace() } }
                .accessibilityLabel(field == .name ? "Name" : "Description")
        } else {
            HStack(spacing: DSSpace.s025) {
                Text(value.wrappedValue.isEmpty ? placeholder : value.wrappedValue).dsDocumentText(style)
                    .foregroundStyle((value.wrappedValue.isEmpty ? DSColor.textTertiary : .textPrimary).color)
                if field == .name {
                    Rectangle().fill(DSColor.accentDefault.color).frame(width: DSBorder.focus, height: style.lineHeight - 4)
                }
            }
        }
    }
}

/// «Delete space “Name”?»: meetings go back to Inbox, people and promises stay.
struct DSSpaceDeleteOverlay: View {
    let name: String
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    static func message(_ name: String) -> String {
        "Meetings in \(name) go back to Inbox. Its context and resources are deleted; people and promises stay."
    }
    var body: some View {
        DSConfirmDialog(title: "Delete space “\(name)”?", message: Self.message(name), confirmTitle: "Delete space",
                          label: "Delete space", width: DSSpacesMetrics.deleteWidth, identifier: "space-delete", cancel: cancel, confirm: delete)
    }
}

// MARK: - Sidebar

/// Sidebar Inbox row (first item) with its count; reads the model in its own body.
struct DSInboxNavItem: View {
    let spaces: SpacesModel
    var active = false
    var action: () -> Void
    var body: some View {
        let count = spaces.inboxCount
        DSSidebarItem(title: "Inbox", icon: .objectCalendar, lucide: "inbox", trailing: count > 0 ? "\(count)" : nil, active: active, action: action)
            .accessibilityValue(count > 0 ? "\(count) items" : "Empty")
            .dsShellMeasurement("sidebar-inbox")
    }
}

/// The Spaces section: header with «+» and the spaces as bare 16 glyphs in their color.
struct DSSpacesSidebarSection: View {
    let spaces: SpacesModel
    var selected: UUID?
    var open: (UUID) -> Void
    @State private var headerHover = false
    var body: some View {
        let list = spaces.spaces
        VStack(alignment: .leading, spacing: DSLayout.sidebarItemGap) {
            HStack {
                Text("Spaces").dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
                Spacer(minLength: 0)
                // Shown on hover; drawn clear (not opacity 0) so VoiceOver and keyboard still reach it.
                let visible = headerHover || list.isEmpty
                DSIconButton(label: "New space", slot: DSSize.controlXs - 2, revealed: visible, action: spaces.startNewSpace) {
                    DSLucideIcon(name: "plus", size: DSSize.iconMd)
                }.dsShellMeasurement("sidebar-new-space")
            }.padding(.leading, DSSpace.s125).padding(.trailing, DSSpace.s050).frame(height: DSSize.iconLg)
                .padding(.top, DSLayout.sectionTop - DSSpace.s025).padding(.bottom, DSSpace.s050 - DSSpace.s025)
                .dsHover($headerHover)
            // Drag a row (past AppKit's threshold; a click still opens it) or use Move up/down.
            DSReorderList(items: list, rowHeight: DSSize.controlSm, spacing: DSLayout.sidebarItemGap,
                            dropTail: DSReorderMetrics.sidebarDropTail,
                            move: { id, index in spaces.moveAnnounced(id, to: index) }, tap: open) { space, _, _ in
                DSSidebarItem(title: space.name, icon: .objectCalendar, glyph: AnyView(DSSpaceGlyph(space: space)), active: selected == space.id) { open(space.id) }
                    .contextMenu {
                        // The sidebar row offers what the space page's actions menu does.
                        Button("Rename") { open(space.id); spaces.startRename(space.id) }
                        Button("Move up") { spaces.moveAnnounced(space.id, by: -1) }.disabled(!spaces.canMove(space.id, by: -1))
                        Button("Move down") { spaces.moveAnnounced(space.id, by: 1) }.disabled(!spaces.canMove(space.id, by: 1))
                        Divider()
                        Button("Delete space…", role: .destructive) { spaces.pendingDeletion = space.id }
                    }
                    .accessibilityHint("Drag to reorder, or use the Move up and Move down actions.")
                    .dsMoveActions(up: spaces.canMove(space.id, by: -1), down: spaces.canMove(space.id, by: 1)) { spaces.moveAnnounced(space.id, by: $0) }
                    .dsShellMeasurement("sidebar-space-" + space.name.lowercased())
            }
        }.onHover { inside in headerHover = inside }
    }
}

// MARK: - Inbox parts

/// Inbox list row: icon, title 14 medium, reason 13, date on the right.
struct DSInboxRow: View {
    let item: InboxItem
    let date: String
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: DSSpace.s150) {
                DSInboxGlyph(item: item).padding(.top, DSSpace.s025)
                VStack(alignment: .leading, spacing: DSSpace.s025) {
                    Text(item.title).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                    Text(item.reason).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(date).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).padding(.top, DSSpace.s025)
            }.padding(DSSpace.s125)
                .background(selected ? DSColor.bgNavActive.color : hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).dsHover($hover)
            .accessibilityLabel(DSNoteRow.spokenLabel(title: item.title, detail: item.reason, time: date)).accessibilityAddTraits(selected ? .isSelected : [])
            .dsShellMeasurement("inbox-row")
    }
}

/// Recording = waveform, calendar meeting = calendar, promise = its triage status glyph.
struct DSInboxGlyph: View {
    let item: InboxItem
    var size: CGFloat = DSSize.iconMd
    var body: some View {
        Group {
            switch item {
            case .card(let card):
                DSLucideIcon(name: card.meeting != nil ? "calendar" : "audio-lines", size: size).foregroundStyle(DSColor.textSecondary.color)
            case .promise(let item): DSPromiseStatusGlyph(status: item.promise.status, size: size)
            }
        }.frame(width: size, height: size)
    }
}

/// The agent's note on a card left in Inbox.
struct DSAgentNote: View {
    let space: SpaceRecord
    let reason: String
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            DSSpaceGlyph(space: space)
            Text(reason).dsText(.footnote).foregroundStyle(DSColor.textBody.color).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, DSSpace.s150).padding(.vertical, DSSpace.s125)
            .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
            .accessibilityElement(children: .combine).dsShellMeasurement("inbox-agent-note")
    }
}

/// «Date Thu, Oct 22 · 18:02  Recording 2 h 6 min» (Inbox meta line).
struct DSInboxMeta: View {
    let label: String
    let value: String
    var body: some View {
        HStack(spacing: DSSpace.s075) {
            Text(label).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
            Text(value).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
        }.accessibilityElement(children: .combine)
    }
}
