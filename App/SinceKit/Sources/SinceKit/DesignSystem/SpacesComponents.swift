import AppKit
import SwiftUI

// Spaces UI components.

enum MeetSpacesMetrics {
    static let headerGlyph: CGFloat = 32
    static let menuWidth: CGFloat = 272
    static let inboxList: CGFloat = 380
    static let inboxBody: CGFloat = 640
    static let inboxBodyInset: CGFloat = MeetSpace.s200
    static let sheetWidth: CGFloat = 560
    static let sheetTop: CGFloat = 180
    static let sheetTile: CGFloat = 36
    static let resourceWidth: CGFloat = 340
    static let deleteWidth: CGFloat = 380
    static let labelHeight: CGFloat = 24
    static let propertyLabel: CGFloat = 96
}

private struct MeetSpacesKey: EnvironmentKey { static let defaultValue: SpacesModel? = nil }
extension EnvironmentValues {
    /// The window's Spaces model: feed labels and the Space properties read it in their own bodies.
    var meetSpaces: SpacesModel? {
        get { self[MeetSpacesKey.self] }
        set { self[MeetSpacesKey.self] = newValue }
    }
}

// MARK: - Glyphs

/// A space's icon bare in its color (sidebar 16, crumbs 14, header 32), as the note icon:
/// Lucide in the space color or an emoji. A space without an icon (an agent may create one)
/// shows Lucide `box`, the New space default, never a letter.
struct MeetSpaceGlyph: View {
    let space: SpaceRecord
    var size: CGFloat = MeetSize.iconMd
    static let defaultIcon = "box"
    var body: some View {
        let appearance = NoteIconAppearance(title: space.name, icon: space.noteIcon, tileColor: space.tileColor)
        Group {
            switch appearance.glyph {
            case .lucide(let name): MeetLucideIcon(name: name, size: size).foregroundStyle(appearance.color.color)
            case .emoji(let value): Text(value).font(.system(size: size * 0.9)).fixedSize()
            case .letter, .calendar: MeetLucideIcon(name: MeetSpaceGlyph.defaultIcon, size: size).foregroundStyle(appearance.color.color)
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// «No space» mark: a dashed circle, as an empty Linear property.
struct MeetNoSpaceGlyph: View {
    var size: CGFloat = 12
    var body: some View {
        Circle().strokeBorder(style: StrokeStyle(lineWidth: MeetBorder.thin, dash: [2, 2]))
            .foregroundStyle(MeetColor.textSecondary.color).frame(width: size, height: size)
            .frame(width: MeetSize.iconMd, height: MeetSize.iconMd).accessibilityHidden(true)
    }
}

/// Lucide `chevron-down` (the bundle has only `chevron-right`).
struct MeetChevronDown: View {
    var size: CGFloat = MeetSize.iconSm
    var body: some View {
        MeetIconView(icon: .chevronRight, size: size).rotationEffect(.degrees(90)).accessibilityHidden(true)
    }
}

/// Lucide `list-filter` (three shrinking lines), outside the bundled set.
struct MeetFilterGlyph: View {
    var size: CGFloat = MeetSize.iconMd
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
struct MeetSpaceLabel: View {
    let space: SpaceRecord
    var body: some View {
        HStack(spacing: MeetSpace.s075) {
            MeetSpaceGlyph(space: space, size: MeetSize.iconXs)
            Text(space.name).meetDocumentText(MeetPromisesMetrics.chipText).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1)
        }.padding(.horizontal, MeetSpace.s100).frame(height: MeetSpacesMetrics.labelHeight)
            .overlay(Capsule().strokeBorder(MeetColor.borderStrong.color, lineWidth: MeetBorder.hairline))
            .accessibilityElement(children: .ignore).accessibilityLabel("Space " + space.name)
            .meetShellMeasurement("space-label")
    }
}

/// The feed row's space label. Reads the Spaces model in its own body, so a Spaces
/// write redraws the labels and not the feed sections.
struct MeetSpaceFeedLabel: View {
    let spaces: SpacesModel
    let cardID: UUID
    var body: some View {
        if let space = spaces.space(forCard: cardID) { MeetSpaceLabel(space: space) }
    }
}

// MARK: - Picker

/// Space picker: filter, spaces with their glyphs (the current one tinted; the
/// agent's suggestion leads with a caption but is not tinted), then «Keep in Inbox»
/// or «No space». Meetings never get «No space»; a person may.
struct MeetSpaceMenu: View {
    private enum RowID: Hashable { case space(UUID), clear }
    let spaces: [SpaceRecord]
    var selected: UUID?
    var suggested: UUID? = nil
    /// The trailing row: «Keep in Inbox» in Inbox, «No space» elsewhere; nil leaves it out.
    var clearTitle: String? = nil
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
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
        let entries = shown.map { space in MeetPickerEntry(RowID.space(space.id)) { choose(space.id) } }
            + (showsClear ? [MeetPickerEntry(RowID.clear) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("space", hasValue: selected != nil))
            MeetPickerList(picker: picker) {
                ForEach(shown) { space in
                    let id = RowID.space(space.id)
                    MeetPickerRow(title: space.name, detail: space.id == suggested ? "Suggested" : nil, selected: space.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        MeetSpaceGlyph(space: space)
                    } action: { choose(space.id) }.id(id)
                }
                if shown.isEmpty { MeetPickerEmptyRow(text: spaces.isEmpty ? "No spaces yet" : "No results") }
            }
            if let clearTitle, query.isEmpty {
                if !spaces.isEmpty { MeetPickerSeparator() }
                MeetPickerRow(title: clearTitle, selected: clearTitle == "No space" && selected == nil,
                              highlighted: active == AnyHashable(RowID.clear), onHighlight: { picker.hover(RowID.clear) },
                              secondary: clearTitle == "No space") {
                    if clearTitle == "No space" { MeetDashedGlyph(circle: true) }
                    else { MeetLucideIcon(name: "inbox", size: MeetSize.iconMd).foregroundStyle(MeetColor.textSecondary.color) }
                } action: { choose(nil) }
            }
        }.modifier(MeetPickerSheet(width: MeetSpacesMetrics.menuWidth, label: "Space"))
            .meetPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Settings › Calendars: the space a calendar's new meetings go to.
struct MeetSpaceSelect: View {
    let spaces: [SpaceRecord]
    let selected: SpaceRecord?
    let calendar: String
    var choose: (UUID?) -> Void
    @State private var open = false
    @State private var hover = false
    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: MeetSpace.s075) {
                if let selected { MeetSpaceGlyph(space: selected, size: MeetSize.iconSm) }
                Text(selected?.name ?? "No space").meetText(.caption).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
                MeetChevronDown(size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
            }.padding(.leading, MeetSpace.s125).padding(.trailing, MeetSpace.s100).frame(height: MeetSize.controlXs + MeetSpace.s050)
                .background((open || hover ? MeetColor.bgActive : .bgHover).color, in: Capsule())
                .overlay(Capsule().strokeBorder((open || hover ? MeetColor.borderTertiary : .borderStrong).color, lineWidth: MeetBorder.hairline))
                .contentShape(Capsule())
        }.buttonStyle(.plain).meetHover($hover)
            .accessibilityLabel("Space for " + calendar).accessibilityValue(selected?.name ?? "No space")
            .meetPopover(isPresented: $open, alignment: .trailing, constrainToWindow: true) {
                MeetSpaceMenu(spaces: spaces, selected: selected?.id, clearTitle: "No space") { id in open = false; choose(id) }
            }
            .meetShellMeasurement("calendar-space-select")
    }
}

/// The meeting's Space row on top of Properties; the value opens the picker.
struct MeetNoteSpaceProperty: View {
    let spaces: SpacesModel
    let cardID: UUID
    @State private var open = false
    var body: some View {
        let space = spaces.space(forCard: cardID)
        MeetProperty(label: "Space", spokenValue: space?.name ?? "No space", hint: "Move to another space", open: $open) {
            Group {
                if let space { MeetSpaceGlyph(space: space, size: MeetNoteSidebarMetrics.icon) } else { MeetNoSpaceGlyph() }
            }.frame(width: MeetNoteSidebarMetrics.icon, height: MeetNoteSidebarMetrics.icon)
            Text(space?.name ?? "No space").meetText(.footnote)
                .foregroundStyle((space == nil ? MeetColor.textTertiary : .textBody).color).lineLimit(1)
        } picker: {
            // No «Move to Inbox» here: a placed card changes space; only the Inbox keeps a card out.
            MeetSpaceMenu(spaces: spaces.spaces, selected: space?.id, suggested: space == nil ? spaces.proposal(forCard: cardID)?.space.id : nil) { id in
                open = false
                if let id { spaces.move(card: cardID, to: id) }
            }
        }.meetShellMeasurement("sidebar-space")
        // A refused move says why under the row.
        MeetInlineError(message: spaces.error(for: .item(cardID)), style: .caption)
            .padding(.horizontal, MeetSpace.s150).padding(.bottom, MeetSpace.s050)
    }
}

/// The person's Space in Properties (owner or agent sets it, else derived).
struct MeetPersonSpaceProperty: View {
    let spaces: SpacesModel
    let personID: UUID
    @State private var open = false
    var body: some View {
        let space = spaces.space(forPerson: personID)
        MeetProperty(label: "Space", spokenValue: space?.name ?? "No space", open: $open) {
            if let space {
                HStack(spacing: MeetSpace.s075) {
                    MeetSpaceGlyph(space: space)
                    Text(space.name).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                }
            } else { MeetPersonEmptyValue(title: "Add space") { MeetNoSpaceGlyph() } }
        } picker: {
            MeetSpaceMenu(spaces: spaces.spaces, selected: space?.id, clearTitle: "No space") { id in
                open = false; spaces.setSpace(id, forPerson: personID)
            }
        }.meetShellMeasurement("person-space")
        // A refused change says why under the row.
        MeetInlineError(message: spaces.error(for: .person(personID)), style: .caption)
    }
}

// MARK: - Space page parts

/// Space page top bar: «glyph Name», the More menu (Rename, Delete space…) and the panel toggle.
struct MeetSpaceTopBar: View {
    let space: SpaceRecord
    var collapsed = false
    var fullScreen = false
    var rename: () -> Void = {}
    var delete: () -> Void = {}
    @AppStorage(MeetNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var moreOpen = false
    var body: some View {
        MeetPageBar(id: "space-top-bar", collapsed: collapsed, fullScreen: fullScreen) {
            HStack(spacing: MeetSpace.s075) {
                MeetSpaceGlyph(space: space, size: MeetSize.iconSm)
                Text(space.name).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
            }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                .accessibilityElement(children: .combine).meetShellMeasurement("space-crumb")
        } trailing: {
            MeetButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("Space actions")
                .meetGlassMenu(isPresented: $moreOpen, width: MeetGlassMenuMetrics.noteWidth, items: [
                    MeetGlassMenuItem(id: "space-rename", title: "Rename", icon: .pencil, action: rename),
                    MeetGlassMenuItem(id: "space-delete", title: "Delete space…", icon: .trash2, action: delete)
                ], label: "Space actions")
            MeetNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Space Resources row: favicon (or built-in brand mark) and the title; «✕» on hover removes it.
struct MeetResourceRow: View {
    let resource: SpaceResource
    var edit: () -> Void = {}
    var remove: () -> Void = {}
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @State private var hover = false
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        let lit = hover || preview == .hover
        // The row's button takes the whole lit row; «✕» is its own button drawn over it.
        Button {
            if let url = URL(string: resource.url) { open(url) }
        } label: {
            HStack(spacing: MeetSpace.s100) {
                Group {
                    if let url = URL(string: resource.url) { MeetLinkIconView(url: url) }
                    else { MeetIconView(icon: .link, size: MeetSize.iconMd) }
                }.frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                Text(resource.displayTitle).meetText(.footnote).foregroundStyle((lit ? MeetColor.textPrimary : .textBody).color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if lit { Color.clear.frame(width: MeetSize.controlXs) }
            }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
                .meetCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).help(resource.url).accessibilityLabel(resource.displayTitle).accessibilityHint("Open link")
            .overlay(alignment: .trailing) {
                if lit {
                    MeetIconButton(label: "Remove " + resource.displayTitle, backdrop: .raised, help: "Remove", action: remove) {
                        MeetIconView(icon: .actionClose, size: MeetSize.iconSm)
                    }.meetShellMeasurement("space-resource-remove").padding(.trailing, MeetSpace.s150)
                }
            }
            .meetHover($hover)
            .contextMenu {
                Button("Edit resource…", action: edit)
                Button("Remove", role: .destructive, action: remove)
            }
            .accessibilityAction(named: "Remove", remove)
            .meetShellMeasurement("space-resource-row")
    }
}

/// «+ Add resource» / «+ Add person» row of an empty card.
struct MeetSidebarAddRow: View {
    let title: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s100) {
                MeetLucideIcon(name: "plus", size: MeetSize.iconSm).frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                Text(title).meetText(.footnote)
                Spacer(minLength: 0)
            }.foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
                .padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
                .meetCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover).accessibilityLabel(title)
            .meetShellMeasurement("sidebar-add-row")
    }
}

/// Card header with a count and a trailing «+» (Resources 3 +, People 3 +).
struct MeetSpaceCardHeader: View {
    let title: String
    var count: Int? = nil
    var add: (() -> Void)? = nil
    var addLabel = "Add"
    var body: some View {
        HStack(spacing: MeetSpace.s075) {
            Text(title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
            if let count, count > 0 { Text("\(count)").meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color) }
            Spacer(minLength: 0)
            if let add {
                MeetIconButton(label: addLabel, help: "", action: add) { MeetLucideIcon(name: "plus", size: MeetSize.iconMd) }
            }
        }.padding(.leading, MeetSpace.s150).padding(.trailing, MeetSpace.s100).frame(height: MeetNoteSidebarMetrics.row)
            .accessibilityElement(children: .contain)
    }
}

/// People card row: avatar 28, name and role, the space's meeting count.
/// `remove` only for an explicit member: a derived one follows their meetings.
struct MeetSpacePersonRow: View {
    let row: CompanyPersonRow
    var open: () -> Void = {}
    var remove: (() -> Void)? = nil
    var body: some View {
        if let remove {
            MeetCompanyPersonRow(row: row, action: open)
                .contextMenu { Button("Remove from space", role: .destructive, action: remove) }
                .accessibilityAction(named: "Remove from space", remove)
        } else {
            MeetCompanyPersonRow(row: row, action: open)
        }
    }
}

/// Add person picker: search over people not yet in the space.
struct MeetSpacePersonMenu: View {
    let people: [Person]
    var choose: (UUID) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
    private var shown: [Person] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = text.isEmpty ? people : people.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.contactEmail?.localizedCaseInsensitiveContains(text) == true }
        return Array(list.prefix(50))
    }
    var body: some View {
        let shown = shown
        let entries = shown.map { person in MeetPickerEntry(person.id) { choose(person.id) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: nil, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            MeetPickerSearch(query: $query, prompt: "Add person…")
            MeetPickerList(picker: picker) {
                ForEach(shown) { person in
                    MeetPickerRow(title: person.displayName, detail: person.role,
                                  highlighted: active == AnyHashable(person.id),
                                  onHighlight: { picker.hover(person.id) }) {
                        MeetPersonAvatar(person: person, size: MeetSize.iconLg)
                    } action: { choose(person.id) }.id(person.id)
                }
                if shown.isEmpty { MeetPickerEmptyRow(text: people.isEmpty ? "Everyone is already here" : "No results") }
            }
        }.modifier(MeetPickerSheet(width: MeetSpacesMetrics.menuWidth, label: "Add person"))
            .meetPicker(picker, entries: entries, filter: query)
    }
}

// MARK: - Add resource

/// «Add resource»: the link with its site icon, an optional title, Cancel and Add.
struct MeetResourceEditor: View {
    @ObservedObject var editor: NoteLinkEditor
    var editing = false
    var save: (_ url: String, _ title: String) throws -> Void
    var cancel: () -> Void
    @State private var error: String?
    @State private var submitter = LinkPopoverSubmitter()
    private enum Field { case url, title }
    @FocusState private var focused: Field?
    @Environment(\.meetNativeControls) private var nativeControls
    init(editor: NoteLinkEditor, editing: Bool = false, save: @escaping (String, String) throws -> Void, cancel: @escaping () -> Void) {
        self.editor = editor; self.editing = editing; self.save = save; self.cancel = cancel
    }
    init(url: String = "", title: String = "", editing: Bool = false, save: @escaping (String, String) throws -> Void, cancel: @escaping () -> Void) {
        self.init(editor: NoteLinkEditor(linkID: editing ? UUID() : nil, url: url, title: title), editing: editing, save: save, cancel: cancel)
    }
    private var link: URL? { (try? NormalizedNoteLink.normalize(editor.url, title: editor.title)).flatMap { URL(string: $0.url) } }
    private var canSubmit: Bool { !editor.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s125) {
            Text(editing ? "Edit resource" : "Add resource").meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
                .padding(.horizontal, MeetSpace.s050)
            field(text: $editor.url, placeholder: "Paste a link", kind: .url)
            field(text: $editor.title, placeholder: "Title", kind: .title)
            MeetInlineError(message: error, style: .caption).padding(.horizontal, MeetSpace.s050)
            HStack(spacing: MeetSpace.s100) {
                Spacer(minLength: 0)
                MeetButton(title: "Cancel", variant: .secondary, action: cancel).keyboardShortcut(.cancelAction)
                // Any typed link can be submitted: a refused one (javascript:, say) says why.
                MeetButton(title: editing ? "Save" : "Add", variant: .primary, action: performSubmit)
                    .disabled(!canSubmit).keyboardShortcut(.defaultAction)
            }.padding(.top, MeetSpace.s050)
        }.frame(width: MeetSpacesMetrics.resourceWidth - 2 * MeetSpace.s150, alignment: .leading).padding(MeetSpace.s150)
            .background(MeetColor.glassSheet.color, in: RoundedRectangle(cornerRadius: MeetRadius.popover))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.popover).strokeBorder(MeetColor.borderTertiary.color, lineWidth: MeetBorder.hairline))
            .compositingGroup()
            .shadow(color: MeetColor.shadowPopover.color, radius: MeetLayout.shadowRadius, y: MeetLayout.shadowY)
            .environment(\.meetSurface, .glassSheet)
            .meetLinkSubmit(using: submitter, enabled: canSubmit, action: submit)
            .onAppear { focused = .url }.onExitCommand(perform: cancel)
            .onChange(of: editor.url) { _, _ in error = nil }
            .onChange(of: editor.title) { _, value in error = nil; if value.count > SpaceFieldLimit.resourceTitle { editor.title = value.meetCapped(SpaceFieldLimit.resourceTitle) } }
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
        return HStack(spacing: MeetSpace.s100) {
            if kind == .url {
                Group {
                    if let link { MeetLinkIconView(url: link) } else { MeetIconView(icon: .link, size: MeetSize.iconMd).foregroundStyle(MeetColor.textTertiary.color) }
                }.frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
            }
            if nativeControls {
                TextField("", text: text, prompt: Text(placeholder).foregroundColor(MeetColor.textTertiary.color))
                    .textFieldStyle(.plain).meetText(.footnote).foregroundStyle(MeetColor.textPrimary.color)
                    .focused($focused, equals: kind).accessibilityLabel(kind == .url ? "Link" : "Title")
            } else {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue).meetText(.footnote)
                    .foregroundStyle((text.wrappedValue.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            }
            if kind == .title { Text("Optional").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color) }
        }.padding(.horizontal, MeetSpace.s150).frame(maxWidth: .infinity).frame(height: MeetSize.controlLg)
            .background(MeetColor.bgSurface.color, in: Capsule())
            .overlay(Capsule().strokeBorder((active ? MeetColor.focusRing : .borderStrong).color, lineWidth: active ? MeetBorder.focus : MeetBorder.hairline))
    }
}

// MARK: - Dialogs

/// New space: icon, name and description; Cancel and Create space.
struct MeetNewSpaceSheet: View {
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
    @Environment(\.meetNativeControls) private var nativeControls
    var body: some View {
        let draft = spaces.draft ?? last ?? SpaceDraft()
        let preview = SpaceRecord.draft(name: draft.name.isEmpty ? "Space" : draft.name, icon: draft.icon, color: draft.isLucide ? draft.color ?? "" : "")
        MeetCreateModal(width: MeetSpacesMetrics.sheetWidth, top: MeetSpacesMetrics.sheetTop, label: "New space", primaryTitle: "Create space",
                        canSubmit: draft.canCreate,
                        submitHelp: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a name" : draft.canCreate ? "" : "Shorten the text to fit",
                        dismiss: spaces.cancelNewSpace, submit: { spaces.createSpace() }) {
            MeetCreateModalTitle(title: "New space")
        } fields: {
            Button { iconOpen.toggle() } label: {
                MeetSpaceGlyph(space: preview, size: MeetSize.iconLg)
                    .frame(width: MeetSpacesMetrics.sheetTile, height: MeetSpacesMetrics.sheetTile)
                    .background(NoteIconAppearance(title: preview.name, icon: preview.noteIcon, tileColor: preview.tileColor).color.color
                        .opacity(MeetIconPickerMetrics.tileOpacity), in: RoundedRectangle(cornerRadius: MeetRadius.item))
            }.buttonStyle(.plain).accessibilityLabel("Choose icon").padding(.bottom, MeetSpace.s050)
                .meetPopover(isPresented: $iconOpen, constrainToWindow: true) {
                    MeetNoteIconPicker(recents: recents, currentIcon: preview.noteIcon, tileColor: preview.tileColor, select: { icon in
                        apply(icon); return true
                    }, close: { iconOpen = false })
                }
            text(binding(\.name), placeholder: "Space name", style: MeetPromisesMetrics.composerTitle, field: .name)
            MeetLimitCaption(count: draft.name.count, limit: SpaceFieldLimit.name)
            text(binding(\.description), placeholder: "Add a description…", style: MeetType.docBody, field: .description)
            MeetLimitCaption(count: draft.description.count, limit: SpaceFieldLimit.description)
            // Only the sheet's own error: the space page behind it shows its own.
            MeetInlineError(message: spaces.error(for: .newSpace), style: .caption)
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
    @ViewBuilder private func text(_ value: Binding<String>, placeholder: String, style: MeetDocumentType, field: Field) -> some View {
        if nativeControls {
            TextField("", text: value, prompt: Text(placeholder).foregroundColor(MeetColor.textTertiary.color))
                .textFieldStyle(.plain).meetDocumentText(style).foregroundStyle(MeetColor.textPrimary.color)
                .focused($focused, equals: field).onSubmit { if field == .name { focused = .description } else { spaces.createSpace() } }
                .accessibilityLabel(field == .name ? "Name" : "Description")
        } else {
            HStack(spacing: MeetSpace.s025) {
                Text(value.wrappedValue.isEmpty ? placeholder : value.wrappedValue).meetDocumentText(style)
                    .foregroundStyle((value.wrappedValue.isEmpty ? MeetColor.textTertiary : .textPrimary).color)
                if field == .name {
                    Rectangle().fill(MeetColor.accentDefault.color).frame(width: MeetBorder.focus, height: style.lineHeight - 4)
                }
            }
        }
    }
}

/// «Delete space “Name”?»: meetings go back to Inbox, people and promises stay.
struct MeetSpaceDeleteOverlay: View {
    let name: String
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    static func message(_ name: String) -> String {
        "Meetings in \(name) go back to Inbox. Its context and resources are deleted; people and promises stay."
    }
    var body: some View {
        MeetConfirmDialog(title: "Delete space “\(name)”?", message: Self.message(name), confirmTitle: "Delete space",
                          label: "Delete space", width: MeetSpacesMetrics.deleteWidth, identifier: "space-delete", cancel: cancel, confirm: delete)
    }
}

// MARK: - Sidebar

/// Sidebar Inbox row (first item) with its count; reads the model in its own body.
struct MeetInboxNavItem: View {
    let spaces: SpacesModel
    var active = false
    var action: () -> Void
    var body: some View {
        let count = spaces.inboxCount
        MeetSidebarItem(title: "Inbox", icon: .objectCalendar, lucide: "inbox", trailing: count > 0 ? "\(count)" : nil, active: active, action: action)
            .accessibilityValue(count > 0 ? "\(count) items" : "Empty")
            .meetShellMeasurement("sidebar-inbox")
    }
}

/// The Spaces section: header with «+» and the spaces as bare 16 glyphs in their color.
struct MeetSpacesSidebarSection: View {
    let spaces: SpacesModel
    var selected: UUID?
    var open: (UUID) -> Void
    @State private var headerHover = false
    var body: some View {
        let list = spaces.spaces
        VStack(alignment: .leading, spacing: MeetLayout.sidebarItemGap) {
            HStack {
                Text("Spaces").meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                Spacer(minLength: 0)
                // Shown on hover; drawn clear (not opacity 0) so VoiceOver and keyboard still reach it.
                let visible = headerHover || list.isEmpty
                MeetIconButton(label: "New space", slot: MeetSize.controlXs - 2, revealed: visible, action: spaces.startNewSpace) {
                    MeetLucideIcon(name: "plus", size: MeetSize.iconMd)
                }.meetShellMeasurement("sidebar-new-space")
            }.padding(.leading, MeetSpace.s125).padding(.trailing, MeetSpace.s050).frame(height: MeetSize.iconLg)
                .padding(.top, MeetLayout.sectionTop - MeetSpace.s025).padding(.bottom, MeetSpace.s050 - MeetSpace.s025)
                .meetHover($headerHover)
            // Drag a row (past AppKit's threshold; a click still opens it) or use Move up/down.
            MeetReorderList(items: list, rowHeight: MeetSize.controlSm, spacing: MeetLayout.sidebarItemGap,
                            dropTail: MeetReorderMetrics.sidebarDropTail,
                            move: { id, index in spaces.moveAnnounced(id, to: index) }, tap: open) { space, _, _ in
                MeetSidebarItem(title: space.name, icon: .objectCalendar, glyph: AnyView(MeetSpaceGlyph(space: space)), active: selected == space.id) { open(space.id) }
                    .contextMenu {
                        // The sidebar row offers what the space page's actions menu does.
                        Button("Rename") { open(space.id); spaces.startRename(space.id) }
                        Button("Move up") { spaces.moveAnnounced(space.id, by: -1) }.disabled(!spaces.canMove(space.id, by: -1))
                        Button("Move down") { spaces.moveAnnounced(space.id, by: 1) }.disabled(!spaces.canMove(space.id, by: 1))
                        Divider()
                        Button("Delete space…", role: .destructive) { spaces.pendingDeletion = space.id }
                    }
                    .accessibilityHint("Drag to reorder, or use the Move up and Move down actions.")
                    .meetMoveActions(up: spaces.canMove(space.id, by: -1), down: spaces.canMove(space.id, by: 1)) { spaces.moveAnnounced(space.id, by: $0) }
                    .meetShellMeasurement("sidebar-space-" + space.name.lowercased())
            }
        }.onHover { inside in headerHover = inside }
    }
}

// MARK: - Inbox parts

/// Inbox list row: icon, title 14 medium, reason 13, date on the right.
struct MeetInboxRow: View {
    let item: InboxItem
    let date: String
    var selected = false
    var action: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MeetSpace.s150) {
                MeetInboxGlyph(item: item).padding(.top, MeetSpace.s025)
                VStack(alignment: .leading, spacing: MeetSpace.s025) {
                    Text(item.title).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                    Text(item.reason).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(date).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).padding(.top, MeetSpace.s025)
            }.padding(MeetSpace.s125)
                .background(selected ? MeetColor.bgNavActive.color : hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).meetHover($hover)
            .accessibilityLabel(MeetNoteRow.spokenLabel(title: item.title, detail: item.reason, time: date)).accessibilityAddTraits(selected ? .isSelected : [])
            .meetShellMeasurement("inbox-row")
    }
}

/// Recording = waveform, calendar meeting = calendar, promise = its triage status glyph.
struct MeetInboxGlyph: View {
    let item: InboxItem
    var size: CGFloat = MeetSize.iconMd
    var body: some View {
        Group {
            switch item {
            case .card(let card):
                MeetLucideIcon(name: card.meeting != nil ? "calendar" : "audio-lines", size: size).foregroundStyle(MeetColor.textSecondary.color)
            case .promise(let item): MeetPromiseStatusGlyph(status: item.promise.status, size: size)
            }
        }.frame(width: size, height: size)
    }
}

/// The agent's note on a card left in Inbox.
struct MeetAgentNote: View {
    let space: SpaceRecord
    let reason: String
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            MeetSpaceGlyph(space: space)
            Text(reason).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, MeetSpace.s150).padding(.vertical, MeetSpace.s125)
            .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
            .accessibilityElement(children: .combine).meetShellMeasurement("inbox-agent-note")
    }
}

/// «Date Thu, Oct 22 · 18:02  Recording 2 h 6 min» (Inbox meta line).
struct MeetInboxMeta: View {
    let label: String
    let value: String
    var body: some View {
        HStack(spacing: MeetSpace.s075) {
            Text(label).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
            Text(value).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
        }.accessibilityElement(children: .combine)
    }
}
