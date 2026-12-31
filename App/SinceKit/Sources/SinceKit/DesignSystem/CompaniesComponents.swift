import AppKit
import SwiftUI

// Companies UI components.

enum DSCompaniesMetrics {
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

private struct DSFaviconStoreKey: EnvironmentKey {
    static let defaultValue: FaviconStore = .shared
}
extension EnvironmentValues {
    var dsFaviconStore: FaviconStore {
        get { self[DSFaviconStoreKey.self] }
        set { self[DSFaviconStoreKey.self] = newValue }
    }
}

/// The company logo: the site's icon by the first domain, the same
/// source as link icons (`BuiltInLinkIcon`, else `FaviconStore`), in a tile with a
/// 0.5 border; a letter on the company's palette color until it loads or without one.
/// The company's own image (Change logo…, save_company logo) comes first everywhere.
struct DSCompanyLogo: View {
    let company: CompanyRecord
    var size: CGFloat = DSCompaniesMetrics.listLogo
    var store: FaviconStore? = nil
    @Environment(\.dsFaviconStore) private var environmentStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dsNativeControls) private var nativeControls
    @State private var image: NSImage?
    private var faviconStore: FaviconStore { store ?? environmentStore }
    private var url: URL? { company.domains.first.flatMap { URL(string: "https://" + $0) } }
    private var radius: CGFloat { size <= 16 ? DSRadius.xs : size <= 28 ? DSRadius.sm : 11 }
    var body: some View {
        // The company's own image wins over the built-in brand mark and the favicon.
        let own = company.logo.flatMap(FaviconImages.image)
        let brand = own == nil ? url.flatMap(BuiltInLinkIcon.match) : nil
        Group {
            if let own {
                Image(nsImage: own).renderingMode(.original).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).background(DSColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else if let brand {
                let backed = brand.hasBacking(dark: scheme == .dark)
                Group {
                    if let hex = brand.hex {
                        Image(brand.assetName, bundle: .module).renderingMode(.template).resizable().scaledToFit()
                            .foregroundStyle(Color(nsColor: DSColor.nsColor(hex: hex)))
                    } else {
                        Image(brand.assetName, bundle: .module).renderingMode(.original).resizable().scaledToFit()
                    }
                }.frame(width: size * 0.72, height: size * 0.72)
                    .frame(width: size, height: size)
                    .background(backed ? DSColor.textBody.color : DSColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else if let image {
                Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size).background(DSColor.bgMain.color)
                    .modifier(Tile(radius: radius, border: true))
            } else {
                DSAvatarPalette.color(for: company.id.uuidString).overlay {
                    Text(Self.letter(company))
                        .dsDocumentText(DSDocumentType(size: Self.letterSize(size), lineHeight: ceil(Self.letterSize(size) * 1.2),
                                                           weight: DSWeight.semibold, tracking: 0))
                        .foregroundStyle(DSColor.avatarSandFg.color).lineLimit(1).fixedSize()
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
                .overlay { if border { RoundedRectangle(cornerRadius: radius).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline) } }
        }
    }
}

// MARK: - Labels

extension LabelRecord {
    var tint: Color { NoteIconColor(rawValue: color)?.color ?? DSColor.textSecondary.color }
}

/// A label's Lucide glyph in its color (person Properties, menus, Settings › Labels).
struct DSLabelIcon: View {
    let label: LabelRecord
    var size: CGFloat = DSSize.iconMd
    var body: some View { DSLucideIcon(name: label.icon, size: size).foregroundStyle(label.tint) }
}

/// «No label» / «No company» glyph: a dashed square, as an empty Linear property.
struct DSDashedGlyph: View {
    var circle = false
    var size: CGFloat = 13
    var body: some View {
        Group {
            if circle { Circle().strokeBorder(style: StrokeStyle(lineWidth: DSBorder.thin, dash: [2, 2])) }
            else { RoundedRectangle(cornerRadius: 3).strokeBorder(style: StrokeStyle(lineWidth: DSBorder.thin, dash: [2, 2])) }
        }.foregroundStyle(DSColor.textTertiary.color).frame(width: size, height: size).frame(width: DSSize.iconMd, height: DSSize.iconMd)
    }
}

/// Person page Label menu (S2): filter, labels with their icons, «No label».
struct DSLabelMenu: View {
    private enum RowID: Hashable { case label(UUID), none }
    let labels: [LabelRecord]
    var selected: UUID?
    var choose: (UUID?) -> Void
    @State private var query = ""
    @StateObject private var picker = DSPickerController()
    private var shown: [LabelRecord] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? labels : labels.filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    var body: some View {
        let shown = shown
        let initial = AnyHashable(selected.map { RowID.label($0) } ?? RowID.none)
        let entries = shown.map { label in DSPickerEntry(RowID.label(label.id)) { choose(label.id) } }
            + (query.isEmpty ? [DSPickerEntry(RowID.none) { choose(nil) }] : [])
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        VStack(alignment: .leading, spacing: .zero) {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("label", hasValue: selected != nil))
            DSPickerList(picker: picker) {
                ForEach(shown) { label in
                    let id = RowID.label(label.id)
                    DSPickerRow(title: label.name, selected: label.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        DSLabelIcon(label: label)
                    } action: { choose(label.id) }.id(id)
                }
                if shown.isEmpty { DSPickerEmptyRow(text: labels.isEmpty ? "No labels yet" : "No results") }
            }
            if query.isEmpty {
                if !labels.isEmpty { DSPickerSeparator() }
                DSPickerRow(title: "No label", selected: selected == nil,
                              highlighted: active == AnyHashable(RowID.none), onHighlight: { picker.hover(RowID.none) },
                              secondary: true) { DSDashedGlyph(circle: true) } action: { choose(nil) }
            }
        }.modifier(DSPickerSheet(width: DSCompaniesMetrics.labelMenuWidth, label: "Label"))
            .dsPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// Company menu: search, companies (most recent first; namesakes show their domain),
/// «No company», and «Create company “…”» for a name no company has.
struct DSCompanyMenu: View {
    private enum RowID: Hashable { case company(UUID), none, create }
    let companies: [CompanyRecord]
    var selected: UUID?
    var choose: (PersonCompanyChange) -> Void
    @State private var query: String
    @StateObject private var picker = DSPickerController()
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
        var entries = shown.map { company in DSPickerEntry(RowID.company(company.id)) { choose(.id(company.id)) } }
        if text.isEmpty { entries.append(DSPickerEntry(RowID.none) { choose(.none) }) }
        else if canCreate { entries.append(DSPickerEntry(RowID.create) { choose(.create(text)) }) }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: initial, filter: query)
        return VStack(alignment: .leading, spacing: .zero) {
            DSPickerSearch(query: $query, prompt: DSPickerCopy.prompt("company", hasValue: selected != nil))
            DSPickerList(picker: picker) {
                ForEach(shown) { company in
                    let id = RowID.company(company.id)
                    let namesake = (names[company.displayName.lowercased()]?.count ?? 0) > 1 && !company.name.isEmpty
                    DSPickerRow(title: company.displayName, detail: namesake ? company.domains.first : nil, selected: company.id == selected,
                                  highlighted: active == AnyHashable(id), onHighlight: { picker.hover(id) }) {
                        DSCompanyLogo(company: company, size: DSCompaniesMetrics.smallLogo)
                    } action: { choose(.id(company.id)) }.id(id)
                }
                if shown.isEmpty && !canCreate { DSPickerEmptyRow() }
            }
            if text.isEmpty {
                DSPickerSeparator()
                DSPickerRow(title: "No company", selected: selected == nil,
                              highlighted: active == AnyHashable(RowID.none), onHighlight: { picker.hover(RowID.none) },
                              secondary: true) { DSDashedGlyph() } action: { choose(.none) }
            } else if canCreate {
                if !shown.isEmpty { DSPickerSeparator() }
                DSPickerRow(title: "Create company “\(text)”", highlighted: active == AnyHashable(RowID.create),
                              onHighlight: { picker.hover(RowID.create) }) {
                    DSLucideIcon(name: "plus", size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
                } action: { choose(.create(text)) }
            }
        }.modifier(DSPickerSheet(width: DSCompaniesMetrics.companyMenuWidth, label: "Company"))
            .dsPicker(picker, entries: entries, initial: initial, filter: query)
    }
}

/// A small glass menu with Lucide glyphs (Settings › Labels row: Rename, Icon and color, Delete label…).
struct DSLucideMenu: View {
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
                if item.separated { DSPickerSeparator() }
                DSPickerRow(title: item.title) {
                    DSLucideIcon(name: item.icon, size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
                } action: { dismiss(); item.action() }
            }
        }.modifier(DSPickerSheet(width: DSCompaniesMetrics.labelRowMenuWidth, label: label))
    }
}

/// «Icon and color»: the curated Lucide set and the `update_meeting` palette.
struct DSLabelLookPicker: View {
    let label: LabelRecord
    var choose: (_ icon: String?, _ color: String?) -> Void
    static let icons = ["users", "user", "briefcase", "handshake", "building", "bookmark", "circle", "star", "heart", "flag", "crown",
                        "rocket", "lightbulb", "code", "pen-tool", "wrench", "coffee", "globe", "shield", "phone", "mail", "camera"]
                        .filter { IconCatalog.shared.containsIcon($0) }
    static let colors = ["gray", "slate", "indigo", "blue", "teal", "green", "yellow", "#e78f41", "purple", "red"]
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s100) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(DSSize.controlSm), spacing: DSSpace.s025), count: 7), spacing: DSSpace.s025) {
                ForEach(Self.icons, id: \.self) { icon in
                    Button { choose(icon, nil) } label: {
                        DSLucideIcon(name: icon, size: DSSize.iconMd).foregroundStyle(label.tint)
                            .frame(width: DSSize.controlSm, height: DSSize.controlSm)
                            .background(icon == label.icon ? DSColor.accentTint.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                            .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
                    }.buttonStyle(.plain).accessibilityLabel(icon).accessibilityAddTraits(icon == label.icon ? .isSelected : [])
                }
            }
            DSPickerSeparator()
            HStack(spacing: DSSpace.s075) {
                ForEach(Self.colors, id: \.self) { color in
                    Button { choose(nil, color) } label: {
                        Circle().fill(NoteIconColor(rawValue: color)?.color ?? .gray).frame(width: 18, height: 18)
                            .overlay { if color == label.color { Circle().strokeBorder(DSColor.textPrimary.color, lineWidth: 1.5).padding(-3) } }
                            .frame(width: 22, height: 22).contentShape(Circle())
                    }.buttonStyle(.plain).accessibilityLabel(color).accessibilityAddTraits(color == label.color ? .isSelected : [])
                }
            }.padding(.horizontal, DSSpace.s050)
        }.padding(.vertical, DSSpace.s050)
            .modifier(DSPickerSheet(width: DSCompaniesMetrics.lookWidth, label: "Icon and color"))
    }
}

/// «Delete label “Partner”?» with the number of people who lose it.
struct DSLabelDeleteOverlay: View {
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
        DSConfirmDialog(title: "Delete label “\(name)”?", message: Self.message(people), confirmTitle: "Delete label",
                          label: "Delete label", width: DSCompaniesMetrics.deleteDialogWidth, identifier: "label-delete", cancel: cancel, confirm: delete)
            .dsShellMeasurement("label-delete-dialog")
    }
}

// MARK: - List

/// Companies list column header: 13 medium tertiary; Name, People, Meetings and Last met sort on click,
/// the selected column in text/secondary with a chevron.
struct DSCompaniesTableHeader: View {
    var sort: Binding<CompaniesListSort>? = nil
    var body: some View {
        HStack(spacing: DSCompaniesMetrics.columnGap) {
            column("Name", .name).frame(maxWidth: .infinity, alignment: .leading)
            column("People", .people).frame(width: DSCompaniesMetrics.peopleColumn, alignment: .leading)
            column("Meetings", .meetings, trailing: true).frame(width: DSCompaniesMetrics.countColumn, alignment: .trailing)
            column("Last met", .lastMet, trailing: true).frame(width: DSCompaniesMetrics.lastMetColumn, alignment: .trailing)
        }.dsText(.captionStrong).foregroundStyle(DSColor.textTertiary.color).lineLimit(1)
            .frame(height: DSPeopleMetrics.headerRow)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isHeader)
            .dsShellMeasurement("companies-header")
    }
    @ViewBuilder private func column(_ title: String, _ order: CompaniesListSort, trailing: Bool = false) -> some View {
        if let sort {
            DSSortColumnTitle(title: title, selected: sort.wrappedValue == order, trailing: trailing,
                                id: "companies-sort-\(order.rawValue)") { sort.wrappedValue = order }
        } else {
            Text(title)
        }
    }
}

/// People column: five avatars (20, 1.5 ring), then a round «+N», or «—» when empty.
struct DSCompanyPeopleStack: View {
    let people: [Person]
    var body: some View {
        if people.isEmpty {
            DSTableEmptyCell()
        } else {
            let shown = Array(people.prefix(DSCompaniesMetrics.stackLimit)), overflow = people.count - shown.count
            HStack(spacing: -DSSpace.s075) {
                ForEach(shown) { person in
                    DSPersonAvatar(person: person, size: DSCompaniesMetrics.stackAvatar)
                        .overlay { Circle().strokeBorder(DSColor.bgMain.color, lineWidth: DSHomeMetrics.avatarRing) }
                }
                if overflow > 0 {
                    Text("+\(overflow)").dsDocumentText(DSDocumentType(size: 9, lineHeight: 9, weight: DSWeight.semibold, tracking: -0.2))
                        .foregroundStyle(DSColor.textSecondary.color).lineLimit(1).fixedSize()
                        .frame(width: DSCompaniesMetrics.stackAvatar, height: DSCompaniesMetrics.stackAvatar)
                        .background(DSColor.bgActive.color, in: Circle())
                        .overlay { Circle().strokeBorder(DSColor.bgMain.color, lineWidth: DSHomeMetrics.avatarRing) }
                        .help(people.dropFirst(shown.count).map(\.displayName).joined(separator: ", "))
                }
            }.accessibilityElement(children: .ignore)
                .accessibilityLabel(people.map(\.displayName).joined(separator: ", "))
        }
    }
}

/// Companies list row: logo 28, name 14 medium, people stack, meetings and last met (relative, exact on hover).
struct DSCompanyListRow: View {
    static func spokenLabel(row: CompanyListRow, lastMet: String) -> String {
        let spokenPeople = row.people.isEmpty ? DSTableEmptyCell.spoken : CountFormat.people(row.people.count)
        let spokenMeetings = row.meetingCount > 0 ? CountFormat.meetings(row.meetingCount) : DSTableEmptyCell.spoken
        let trimmedLastMet = lastMet.trimmingCharacters(in: .whitespacesAndNewlines)
        let spokenLastMet = trimmedLastMet.isEmpty ? DSTableEmptyCell.spoken : "last met " + trimmedLastMet
        return DSSpoken.label([row.company.displayName, spokenPeople, spokenMeetings, spokenLastMet])
    }
    let row: CompanyListRow
    let lastMet: String
    var exactDate: String = ""
    var action: () -> Void = {}
    @State private var hover = false
    @FocusState private var focus: Bool
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSCompaniesMetrics.columnGap) {
                DSCompanyLogo(company: row.company, size: DSCompaniesMetrics.listLogo)
                Text(row.company.displayName).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                DSCompanyPeopleStack(people: row.people).frame(width: DSCompaniesMetrics.peopleColumn, alignment: .leading)
                Group {
                    if row.meetingCount > 0 {
                        Text("\(row.meetingCount)").dsText(.caption).monospacedDigit()
                            .foregroundStyle(DSColor.textSecondary.color)
                    } else {
                        DSTableEmptyCell()
                    }
                }.frame(width: DSCompaniesMetrics.countColumn, alignment: .trailing)
                Group {
                    if !lastMet.isEmpty {
                        Text(lastMet).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1)
                    } else {
                        DSTableEmptyCell()
                    }
                }.frame(width: DSCompaniesMetrics.lastMetColumn, alignment: .trailing)
                    .help(exactDate)
            }
            .padding(.horizontal, DSSpace.s150).frame(height: DSSize.noteRow)
            .background(hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.card))
            .contentShape(RoundedRectangle(cornerRadius: DSRadius.card))
            .dsFocus(focus, radius: DSRadius.card)
            .padding(.horizontal, -DSSpace.s150)
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .accessibilityLabel(Self.spokenLabel(row: row, lastMet: lastMet))
            .dsShellMeasurement("company-row")
    }
}

// MARK: - Company page

/// Company page top bar: «Companies / logo Name», the More menu and the panel toggle.
struct DSCompanyTopBar: View {
    let company: CompanyRecord
    var canDelete = false
    var collapsed = false
    var fullScreen = false
    var back: () -> Void = {}
    var delete: () -> Void = {}
    @AppStorage(DSNoteSidebarMetrics.storageKey) private var sidebarVisible = true
    @State private var hover = false
    @State private var moreOpen = false
    var body: some View {
        DSPageBar(id: "company-top-bar", collapsed: collapsed, fullScreen: fullScreen) {
            HStack(spacing: DSSpace.s025) {
                Button(action: back) {
                    HStack(spacing: DSSpace.s075) {
                        DSLucideIcon(name: "building-2", size: DSSize.iconSm).frame(width: DSSize.iconMd, height: DSSize.iconMd)
                            .foregroundStyle(DSColor.textSecondary.color)
                        Text("Companies").dsText(.footnote).foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
                    }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                        .background(hover ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                        .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
                }.buttonStyle(.plain).dsHover($hover)
                    .accessibilityLabel("Companies").accessibilityHint("Back to the list")
                DSIconView(icon: .chevronRight, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                    .frame(width: DSSize.iconMd, height: DSSize.iconMd)
                HStack(spacing: DSSpace.s075) {
                    DSCompanyLogo(company: company, size: DSCompaniesMetrics.smallLogo)
                    Text(company.displayName).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).lineLimit(1)
                }.padding(.horizontal, DSSpace.s075).frame(height: DSDocumentMetrics.crumbHeight)
                    .accessibilityElement(children: .combine)
            }
        } trailing: {
            DSButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("Company actions")
                .dsGlassMenu(isPresented: $moreOpen, width: DSGlassMenuMetrics.noteWidth, items: [
                    DSGlassMenuItem(id: "company-delete", title: canDelete ? "Delete company…" : "Delete company (move its people first)",
                                      icon: .trash2, enabled: canDelete, action: delete)
                ], label: "Company actions")
            DSNoteSidebarToggle(visible: $sidebarVisible, subject: "details")
        }
    }
}

/// Company People card row: avatar 28, name 14 medium and role 13, the bare count on the right.
struct DSCompanyPersonRow: View {
    let row: CompanyPersonRow
    var action: () -> Void = {}
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                DSPersonAvatar(person: row.person, size: DSCompaniesMetrics.personAvatar)
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.person.displayName).dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color)
                        .lineLimit(1).truncationMode(.tail)
                    if let role = row.person.role {
                        Text(role).dsText(.caption).foregroundStyle(DSColor.textSecondary.color).lineLimit(1).truncationMode(.tail)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(row.meetingCount > 0 ? "\(row.meetingCount)" : "").dsText(.caption).monospacedDigit()
                    .foregroundStyle(DSColor.textSecondary.color)
            }.padding(.horizontal, DSSpace.s150 + DSSpace.s050).frame(height: DSCompaniesMetrics.personRow)
                .dsCardRow(hover).contentShape(Rectangle())
        }.buttonStyle(.plain).dsHover($hover)
            .accessibilityLabel(DSSpoken.label([row.person.displayName, row.person.role, row.meetingCount > 0 ? CountFormat.meetings(row.meetingCount) : nil]))
            .dsShellMeasurement("company-person-row")
    }
}
