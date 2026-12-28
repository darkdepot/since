import AppKit
import SwiftUI

// Companies UI components.

enum MeetCompaniesMetrics {
    static let listLogo: CGFloat = 28
    static let headerLogo: CGFloat = 48
    static let smallLogo: CGFloat = 16
    static let peopleColumn: CGFloat = 96
    static let countColumn: CGFloat = 80
    static let lastMetColumn: CGFloat = 96
    static let columnGap: CGFloat = 14
    static let stackAvatar: CGFloat = 20
    static let stackLimit = 5
    static let personRow: CGFloat = 48
    static let personAvatar: CGFloat = 28
    static let companyMenuWidth: CGFloat = 288
    static let labelMenuWidth: CGFloat = 220
    static let labelRowMenuWidth: CGFloat = 200
    static let labelRow: CGFloat = 44
    static let lookWidth: CGFloat = 300
    static let deleteDialogWidth: CGFloat = 380
}

// MARK: - Logo

private struct MeetFaviconStoreKey: EnvironmentKey {
    static let defaultValue: FaviconStore = .shared
}
extension EnvironmentValues {
    var meetFaviconStore: FaviconStore {
        get { self[MeetFaviconStoreKey.self] }
        set { self[MeetFaviconStoreKey.self] = newValue }
    }
}

/// The company logo: the site's icon by the first domain, the same
/// source as link icons (`BuiltInLinkIcon`, else `FaviconStore`), in a tile with a
/// 0.5 border; a letter on the company's palette color until it loads or without one.
/// The company's own image (Change logo…, save_company logo) comes first everywhere.
struct MeetCompanyLogo: View {
    let company: CompanyRecord
    var size: CGFloat = MeetCompaniesMetrics.listLogo
    var store: FaviconStore? = nil
    @Environment(\.meetFaviconStore) private var environmentStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.meetNativeControls) private var nativeControls
    @State private var image: NSImage?
    private var faviconStore: FaviconStore { store ?? environmentStore }
    private var url: URL? { company.domains.first.flatMap { URL(string: "https://" + $0) } }
    private var radius: CGFloat { size <= 16 ? MeetRadius.xs : size <= 28 ? MeetRadius.sm : 11 }
    var body: some View {
        // The company's own image wins over the built-in brand mark and the favicon.
        let own = company.logo.flatMap(FaviconImages.image)
        let brand = own == nil ? url.flatMap(BuiltInLinkIcon.match) : nil
        Group {
            if let own {
                Image(nsImage: own).renderingMode(.original).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).background(MeetColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else if let brand {
                let backed = brand.hasBacking(dark: scheme == .dark)
                Group {
                    if let hex = brand.hex {
                        Image(brand.assetName, bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .foregroundStyle(Color(nsColor: MeetColor.nsColor(hex: hex)))
                    } else {
                        Image(brand.assetName, bundle: .module).renderingMode(.original).resizable().scaledToFit()
                    }
                }.frame(width: size * 0.72, height: size * 0.72)
                    .frame(width: size, height: size)
                    .background(backed ? MeetColor.textBody.color : MeetColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else if let image {
                Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).background(MeetColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else {
                MeetAvatarPalette.color(for: company.id.uuidString).overlay {
                    Text(Self.letter(company))
                        .meetDocumentText(MeetDocumentType(size: Self.letterSize(size), lineHeight: ceil(Self.letterSize(size) * 1.2),
                                                           weight: MeetWeight.semibold, tracking: 0))
                        .foregroundStyle(MeetColor.avatarSandFg.color).lineLimit(1).fixedSize()
                }.frame(width: size, height: size).modifier(Tile(radius: radius, border: false))
            }
        }
        .accessibilityHidden(true)
        .task(id: [company.domains.first ?? "", company.hasLogo ? "own" : ""]) {
            image = nil
            // Image tests render offline: the letter is the stable state.
            guard nativeControls, company.logo == nil, brand == nil, let url, let data = await faviconStore.icon(for: url), !Task.isCancelled else { return }
            image = FaviconImages.image(data)
            if let refreshed = await faviconStore.finishRefresh(for: url), !Task.isCancelled { image = FaviconImages.image(refreshed) }
        }
    }
    static func letter(_ company: CompanyRecord) -> String {
        company.displayName.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "?"
    }
    /// Wonder: 16 → 9, 28 → 12, 48 → 18.
    static func letterSize(_ size: CGFloat) -> CGFloat { size <= 16 ? 9 : size <= 28 ? 12 : 18 }
    private struct Tile: ViewModifier {
        let radius: CGFloat
        let border: Bool
        func body(content: Content) -> some View {
            content.clipShape(RoundedRectangle(cornerRadius: radius))
                .overlay { if border { RoundedRectangle(cornerRadius: radius).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline) } }
        }
    }
}

// MARK: - Labels

extension LabelRecord {
    var tint: Color { NoteIconColor(rawValue: color)?.color ?? MeetColor.textSecondary.color }
}

/// A label's Lucide glyph in its color (person Properties, menus, Settings › Labels).
struct MeetLabelIcon: View {
    let label: LabelRecord
    var size: CGFloat = MeetSize.iconMd
    var body: some View { MeetLucideIcon(name: label.icon, size: size).foregroundStyle(label.tint) }
}

/// «No label» / «No company» glyph: a dashed square, as an empty Linear property.
struct MeetDashedGlyph: View {
    var circle = false
    var size: CGFloat = 13
    var body: some View {
        Group {
            if circle { Circle().strokeBorder(style: StrokeStyle(lineWidth: MeetBorder.thin, dash: [2, 2])) }
            else { RoundedRectangle(cornerRadius: 3).strokeBorder(style: StrokeStyle(lineWidth: MeetBorder.thin, dash: [2, 2])) }
        }.foregroundStyle(MeetColor.textTertiary.color).frame(width: size, height: size).frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
    }
}

/// Person page Label menu (S2): filter, labels with their icons, «No label».
struct MeetLabelMenu: View {
    private enum RowID: Hashable { case label(UUID), none }
    let labels: [LabelRecord]
    var selected: UUID?
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = MeetPickerController()
    private var shown: [LabelRecord] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? labels : labels.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    var body: some View {
        let shown = shown
        let initial = AnyHashable(selected.map { RowID.label($0) } ?? RowID.none)
        let entries = shown.map { label in MeetPickerEntry(RowID.label(label.id)) { choose(label.id) } }
            + (query.isEmpty ? [MeetPickerEntry(RowID.none) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("label", hasValue: selected != nil))
            MeetPickerList(picker: picker) {
                ForEach(shown) { label in
                    let id = RowID.label(label.id)
                    MeetPickerRow(title: label.name, selected: label.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        MeetLabelIcon(label: label)
                    } action: { choose(label.id) }.id(id)
                }
                if shown.isEmpty { MeetPickerEmptyRow(text: labels.isEmpty ? "No labels yet" : "No results") }
            }
            if query.isEmpty {
                if !labels.isEmpty { MeetPickerSeparator() }
                MeetPickerRow(title: "No label", selected: selected == nil,
                              highlighted: active == AnyHashable(RowID.none), onHighlight: { picker.hover(RowID.none) },
                              secondary: true) { MeetDashedGlyph(circle: true) } action: { choose(nil) }
            }
        }.modifier(MeetPickerSheet(width: MeetCompaniesMetrics.labelMenuWidth, label: "Label"))
            .meetPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Company menu: search, companies (most recent first; namesakes show their domain),
/// «No company», and «Create company “…”» for a name no company has.
struct MeetCompanyMenu: View {
    private enum RowID: Hashable { case company(UUID), none, create }
    let companies: [CompanyRecord]
    var selected: UUID?
    var choose: (PersonCompanyChange) -> Void
    @State private var query: String
    @StateObject private var picker = MeetPickerController()
    init(companies: [CompanyRecord], selected: UUID?, query: String = "", choose: @escaping (PersonCompanyChange) -> Void) {
        self.companies = companies; self.selected = selected; self.choose = choose
        _query = State(initialValue: query)
    }
    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var shown: [CompanyRecord] {
        // The current company leads the list.
        guard !text.isEmpty else { return companies.filter { $0.id == selected } + companies.filter { $0.id != selected } }
        return companies.filter { company in
            company.displayName.localizedCaseInsensitiveContains(text) || company.domains.contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }
    private var canCreate: Bool {
        !text.isEmpty && !companies.contains { $0.displayName.compare(text, options: .caseInsensitive) == .orderedSame }
    }
    var body: some View {
        let shown = shown
        let text = text
        let canCreate = canCreate
        let names = Dictionary(grouping: companies, by: { $0.displayName.lowercased() })
        let initial = AnyHashable(selected.map { RowID.company($0) } ?? RowID.none)
        var entries = shown.map { company in MeetPickerEntry(RowID.company(company.id)) { choose(.id(company.id)) } }
        if text.isEmpty { entries.append(MeetPickerEntry(RowID.none) { choose(.none) }) }
        else if canCreate { entries.append(MeetPickerEntry(RowID.create) { choose(.create(text)) }) }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        return VStack(alignment: .leading, spacing: .zero) {
            MeetPickerSearch(query: $query, prompt: MeetPickerCopy.prompt("company", hasValue: selected != nil))
            MeetPickerList(picker: picker) {
                ForEach(shown) { company in
                    let id = RowID.company(company.id)
                    let namesake = (names[company.displayName.lowercased()]?.count ?? 0) > 1 && !company.name.isEmpty
                    MeetPickerRow(title: company.displayName, detail: namesake ? company.domains.first : nil, selected: company.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        MeetCompanyLogo(company: company, size: MeetCompaniesMetrics.smallLogo)
                    } action: { choose(.id(company.id)) }.id(id)
                }
                if shown.isEmpty && !canCreate { MeetPickerEmptyRow() }
            }
            if text.isEmpty {
                MeetPickerSeparator()
                MeetPickerRow(title: "No company", selected: selected == nil,
                              highlighted: active == AnyHashable(RowID.none), onHighlight: { picker.hover(RowID.none) },
                              secondary: true) { MeetDashedGlyph() } action: { choose(.none) }
            } else if canCreate {
                if !shown.isEmpty { MeetPickerSeparator() }
                MeetPickerRow(title: "Create company “\(text)”", highlighted: active == AnyHashable(RowID.create),
                              onHighlight: { picker.hover(RowID.create) }) {
                    MeetLucideIcon(name: "plus", size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
                } action: { choose(.create(text)) }
            }
        }.modifier(MeetPickerSheet(width: MeetCompaniesMetrics.companyMenuWidth, label: "Company"))
            .meetPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// A small glass menu with Lucide glyphs (Settings › Labels row: Rename, Icon and color, Delete label…).
struct MeetLucideMenu: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let icon: String
        var separated = false
        let action: () -> Void
    }
    let items: [Item]
    var label = "Actions"
    var dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            ForEach(items) { item in
                if item.separated { MeetPickerSeparator() }
                MeetPickerRow(title: item.title) {
                    MeetLucideIcon(name: item.icon, size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
                } action: { dismiss(); item.action() }
            }
        }.modifier(MeetPickerSheet(width: MeetCompaniesMetrics.labelRowMenuWidth, label: label))
    }
}

/// «Icon and color»: the curated Lucide set and the `update_meeting` palette.
struct MeetLabelLookPicker: View {
    let label: LabelRecord
    var choose: (_ icon: String?, _ color: String?) -> Void
    static let icons = ["users", "user", "briefcase", "handshake", "building", "bookmark", "circle", "star", "heart", "flag", "crown",
                        "rocket", "lightbulb", "code", "pen-tool", "wrench", "coffee", "globe", "shield", "phone", "mail", "camera"]
                        .filter { IconCatalog.shared.containsIcon($0) }
    static let colors = ["gray", "slate", "indigo", "blue", "teal", "green", "yellow", "#e78f41", "purple", "red"]
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s100) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(MeetSize.controlSm), spacing: MeetSpace.s025), count: 7), spacing: MeetSpace.s025) {
                ForEach(Self.icons, id: \.self) { icon in
                    Button { choose(icon, nil) } label: {
                        MeetLucideIcon(name: icon, size: MeetSize.iconMd).foregroundStyle(label.tint)
                            .frame(width: MeetSize.controlSm, height: MeetSize.controlSm)
                            .background(icon == label.icon ? MeetColor.accentTint.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                            .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
                    }.buttonStyle(.plain).accessibilityLabel(icon).accessibilityAddTraits(icon == label.icon ? .isSelected : [])
                }
            }
            MeetPickerSeparator()
            HStack(spacing: MeetSpace.s075) {
                ForEach(Self.colors, id: \.self) { color in
                    Button { choose(nil, color) } label: {
                        Circle().fill(NoteIconColor(rawValue: color)?.color ?? .gray).frame(width: 18, height: 18)
                            .overlay { if color == label.color { Circle().strokeBorder(MeetColor.textPrimary.color, lineWidth: 1.5).padding(-3) } }
                            .frame(width: 22, height: 22).contentShape(Circle())
                    }.buttonStyle(.plain).accessibilityLabel(color).accessibilityAddTraits(color == label.color ? .isSelected : [])
                }
            }.padding(.horizontal, MeetSpace.s050)
        }.padding(.vertical, MeetSpace.s050)
            .modifier(MeetPickerSheet(width: MeetCompaniesMetrics.lookWidth, label: "Icon and color"))
    }
}

/// «Delete label “Partner”?» with the number of people who lose it.
struct MeetLabelDeleteOverlay: View {
    let name: String
    let people: Int
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    static func message(_ people: Int) -> String {
        switch people {
        case 0: return "No one has this label yet."
        case 1: return "1 person will lose this label. Their company, role and meetings stay as they are."
        default: return "\(people) people will lose this label. Their companies, roles and meetings stay as they are."
        }
    }
    var body: some View {
        MeetConfirmDialog(title: "Delete label “\(name)”?", message: Self.message(people), confirmTitle: "Delete label",
                          label: "Delete label", width: MeetCompaniesMetrics.deleteDialogWidth, identifier: "label-delete", cancel: cancel, confirm: delete)
            .meetShellMeasurement("label-delete-dialog")
    }
}

// MARK: - List

/// Companies list column header: 13 medium tertiary; Name, People, Meetings and Last met sort on click,
/// the selected column in text/secondary with a chevron.
struct MeetCompaniesTableHeader: View {
    var sort: Binding<CompaniesListSort>? = nil
    var body: some View {
        HStack(spacing: MeetCompaniesMetrics.columnGap) {
            column("Name", .name).frame(maxWidth: .infinity, alignment: .leading)
            column("People", .people).frame(width: MeetCompaniesMetrics.peopleColumn, alignment: .leading)
            column("Meetings", .meetings, trailing: true).frame(width: MeetCompaniesMetrics.countColumn, alignment: .trailing)
            column("Last met", .lastMet, trailing: true).frame(width: MeetCompaniesMetrics.lastMetColumn, alignment: .trailing)
        }.meetText(.captionStrong).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1)
            .frame(height: MeetPeopleMetrics.headerRow)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isHeader)
            .meetShellMeasurement("companies-header")
    }
    @ViewBuilder private func column(_ title: String, _ order: CompaniesListSort, trailing: Bool = false) -> some View {
        if let sort {
            MeetSortColumnTitle(title: title, selected: sort.wrappedValue == order, trailing: trailing,
                                id: "companies-sort-\(order.rawValue)") { sort.wrappedValue = order }
        } else {
            Text(title)
        }
    }
}

/// People column: five avatars (20, 1.5 ring), then a round «+N», or «—» when empty.
struct MeetCompanyPeopleStack: View {
    let people: [Person]
    var body: some View {
        if people.isEmpty {
            MeetTableEmptyCell()
        } else {
            let shown = Array(people.prefix(MeetCompaniesMetrics.stackLimit)), overflow = people.count - shown.count
            HStack(spacing: -MeetSpace.s075) {
                ForEach(shown) { person in
                    MeetPersonAvatar(person: person, size: MeetCompaniesMetrics.stackAvatar)
                        .overlay { Circle().strokeBorder(MeetColor.bgMain.color, lineWidth: MeetHomeMetrics.avatarRing) }
                }
                if overflow > 0 {
                    Text("+\(overflow)").meetDocumentText(MeetDocumentType(size: 9, lineHeight: 9, weight: MeetWeight.semibold, tracking: -0.2))
                        .foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).fixedSize()
                        .frame(width: MeetCompaniesMetrics.stackAvatar, height: MeetCompaniesMetrics.stackAvatar)
                        .background(MeetColor.bgActive.color, in: Circle())
                        .overlay { Circle().strokeBorder(MeetColor.bgMain.color, lineWidth: MeetHomeMetrics.avatarRing) }
                        .help(people.dropFirst(shown.count).map(\.displayName).joined(separator: ", "))
                }
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel(people.map(\.displayName).joined(separator: ", "))
        }
    }
}

/// Companies list row: logo 28, name 14 medium, people stack, meetings and last met (relative, exact on hover).
struct MeetCompanyListRow: View {
    static func spokenLabel(row: CompanyListRow, lastMet: String) -> String {
        let spokenPeople = row.people.isEmpty ? MeetTableEmptyCell.spoken : MeetCount.people(row.people.count)
        let spokenMeetings = row.meetingCount > 0 ? MeetCount.meetings(row.meetingCount) : MeetTableEmptyCell.spoken
        let trimmedLastMet = lastMet.trimmingCharacters(in: .whitespacesAndNewlines)
        let spokenLastMet = trimmedLastMet.isEmpty ? MeetTableEmptyCell.spoken : "last met " + trimmedLastMet
        return MeetSpoken.label([row.company.displayName, spokenPeople, spokenMeetings, spokenLastMet])
    }
    let row: CompanyListRow
    let lastMet: String
    var exactDate: String = ""
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetCompaniesMetrics.columnGap) {
                MeetCompanyLogo(company: row.company, size: MeetCompaniesMetrics.listLogo)
                Text(row.company.displayName).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                MeetCompanyPeopleStack(people: row.people).frame(width: MeetCompaniesMetrics.peopleColumn, alignment: .leading)
                Group {
                    if row.meetingCount > 0 {
                        Text("\(row.meetingCount)").meetText(.caption).monospacedDigit()
                            .foregroundStyle(MeetColor.textSecondary.color)
                    } else {
                        MeetTableEmptyCell()
                    }
                }.frame(width: MeetCompaniesMetrics.countColumn, alignment: .trailing)
                Group {
                    if !lastMet.isEmpty {
                        Text(lastMet).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1)
                    } else {
                        MeetTableEmptyCell()
                    }
                }.frame(width: MeetCompaniesMetrics.lastMetColumn, alignment: .trailing)
                    .help(exactDate)
            }
            .padding(.horizontal, MeetSpace.s150).frame(height: MeetSize.noteRow)
            .background(hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: MeetRadius.card))
            .meetFocus(focus, radius: MeetRadius.card)
            .padding(.horizontal, -MeetSpace.s150)
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled()
            .accessibilityLabel(Self.spokenLabel(row: row, lastMet: lastMet))
            .meetShellMeasurement("company-row")
    }
}

// MARK: - Company page

/// Company page top bar: «Companies / logo Name», the More menu and the panel toggle.
struct MeetCompanyTopBar: View {
    let company: CompanyRecord
    var canDelete = false
    var collapsed = false
    var fullScreen = false
    var back: () -> Void = {}
    var delete: () -> Void = {}
    @AppStorage(MeetNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var hover = false
    @State private var moreOpen = false
    var body: some View {
        MeetPageBar(id: "company-top-bar", collapsed: collapsed, fullScreen: fullScreen) {
            HStack(spacing: MeetSpace.s025) {
                Button(action: back) {
                    HStack(spacing: MeetSpace.s075) {
                        MeetLucideIcon(name: "building-2", size: MeetSize.iconSm).frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                            .foregroundStyle(MeetColor.textSecondary.color)
                        Text("Companies").meetText(.footnote).foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
                    }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                        .background(hover ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                        .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
                }.buttonStyle(.plain).meetHover($hover)
                    .accessibilityLabel("Companies").accessibilityHint("Back to the list")
                MeetIconView(icon: .chevronRight, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                    .frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
                HStack(spacing: MeetSpace.s075) {
                    MeetCompanyLogo(company: company, size: MeetCompaniesMetrics.smallLogo)
                    Text(company.displayName).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
                }.padding(.horizontal, MeetSpace.s075).frame(height: MeetDocumentMetrics.crumbHeight)
                    .accessibilityElement(children: .combine)
            }
        } trailing: {
            MeetButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("Company actions")
                .meetGlassMenu(isPresented: $moreOpen, width: MeetGlassMenuMetrics.noteWidth, items: [
                    MeetGlassMenuItem(id: "company-delete", title: canDelete ? "Delete company…" : "Delete company (move its people first)",
                                      icon: .trash2, enabled: canDelete, action: delete)
                ], label: "Company actions")
            MeetNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Company People card row: avatar 28, name 14 medium and role 13, the bare count on the right.
struct MeetCompanyPersonRow: View {
    let row: CompanyPersonRow
    var action: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                MeetPersonAvatar(person: row.person, size: MeetCompaniesMetrics.personAvatar)
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.person.displayName).meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color)
                        .lineLimit(1).truncationMode(.tail)
                    if let role = row.person.role {
                        Text(role).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(row.meetingCount > 0 ? "\(row.meetingCount)" : "").meetText(.caption).monospacedDigit()
                    .foregroundStyle(MeetColor.textSecondary.color)
            }.padding(.horizontal, MeetSpace.s150 + MeetSpace.s050).frame(height: MeetCompaniesMetrics.personRow)
                .meetCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).meetHover($hover)
            .accessibilityLabel(MeetSpoken.label([row.person.displayName, row.person.role, row.meetingCount > 0 ? MeetCount.meetings(row.meetingCount) : nil]))
            .meetShellMeasurement("company-person-row")
    }
}
