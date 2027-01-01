import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// People list: plain table, no toolbar controls, tabs or filter; the column
/// headers sort it.
struct PeopleListScreen: View {
    @Bindable var people: PeopleModel
    var body: some View {
        let rows = people.rows
        VStack(alignment: .leading, spacing: .zero) {
            // A stopped observation says so instead of freezing on old rows.
            if let error = people.loadError {
                DSErrorBanner(title: "Cannot load people", detail: error, retry: people.retryLoad).padding(.bottom, DSSpace.s200)
            }
            if rows.isEmpty {
                DSEmptyPlacement {
                    DSEmptyState(title: "No people yet", detail: "People from your calendar meetings appear here.", lucide: "users")
                }
            } else {
                DSPeopleTableHeader(sort: $people.sort)
                LazyVStack(alignment: .leading, spacing: .zero) {
                    ForEach(rows) { row in
                        DSPersonListRow(row: row, lastMet: row.lastMet.map(people.relative) ?? "",
                                          exactDate: row.lastMet.map { people.format($0, "EEE, MMM d, yyyy") } ?? "") { people.open(row.person.id) }
                    }
                }.padding(.top, DSSpace.s050)
            }
        }
    }
}

/// Person page (Wonder A, S1–S4): app sidebar stays, crumbs in the top bar,
/// header + past meetings in the column, Properties and Meetings cards on the right.
struct PersonPageScreen: View {
    @Bindable var people: PeopleModel
    var companies: CompaniesModel? = nil
    let person: Person
    var collapsed = false
    var fullScreen = false
    var openMeeting: (UUID) -> Void = { _ in }
    var body: some View {
        DSNotePage(back: {}, scrollIdentity: person.id, sidebar: AnyView(PersonSidebar(people: people, companies: companies, person: person)),
                     topBar: AnyView(topBar)) {
            PersonColumn(people: people, companies: companies, person: person, openMeeting: openMeeting)
        }
    }
    private var topBar: some View {
        DSPersonTopBar(person: person, collapsed: collapsed, fullScreen: fullScreen, back: people.showList)
    }
}


enum PersonEditField: Hashable { case name, about, role }

struct PersonColumn: View {
    @Bindable var people: PeopleModel
    var companies: CompaniesModel? = nil
    let person: Person
    var openMeeting: (UUID) -> Void
    @Environment(\.appPromises) private var promises
    @State private var edit = InPlaceEditSession<PersonEditField>()
    @State private var nameDraft = ""
    @State private var aboutDraft = ""
    @State private var photoMenu = false
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            if let error = people.loadError {
                DSErrorBanner(title: "Cannot load people", detail: error, retry: people.retryLoad).padding(.bottom, DSSpace.s250)
            }
            header
            DSInlineError(message: people.editError ?? companies?.editError).padding(.top, DSSpace.s100)
            DSNarrowPanelSlot()
            if let promises {
                // Meetings · Promises N tabs under the header, reusing the meeting tabs component.
                PersonPageTabs(promises: promises, person: person, tab: $people.personTab).padding(.vertical, DSSpace.s250)
                switch people.personTab {
                case .meetings: feed
                case .promises: PersonPromisesTab(promises: promises, person: person)
                }
            } else {
                feed.padding(.top, DSPeopleMetrics.headerToFeed)
            }
        }
        .onChange(of: person.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: nameDraft) { _, _ in if edit.refused == .name { edit.refused = nil; people.clearError() } }
        .onChange(of: aboutDraft) { _, _ in if edit.refused == .about { edit.refused = nil; people.clearError() } }
    }
    private var header: some View {
        let ownerID = person.id, token = edit.token
        return VStack(alignment: .leading, spacing: .zero) {
            DSPageIconButton(label: person.photo == nil ? "Add photo" : "Change photo", open: photoMenu, action: { photoMenu.toggle() }) {
                DSPersonAvatar(person: person, size: DSPeopleMetrics.headerAvatar)
            }
                .dsGlassMenu(isPresented: $photoMenu, width: DSPeopleMetrics.photoMenuWidth, items: photoItems,
                               label: "Photo", alignment: .leading)
                .dsShellMeasurement("person-avatar")
            // The label lives in Properties only (no tag in the header).
            Group {
                if edit.field == .name {
                    DSInPlaceTextEditor(text: $nameDraft, style: DSType.docTitle, color: .textPrimary,
                                          placeholder: person.contactEmail ?? "Name", limit: PersonFieldLimit.text,
                                          accessibilityName: "Name",
                                          tryCommit: { text, kind in commit(.name, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.name, ownerID: ownerID, token: token) })
                } else {
                    Text(person.displayName).dsDocumentText(DSType.docTitle).foregroundStyle(DSColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .dsEditTrigger("Rename") { begin(.name, person.name) }
                }
            }.padding(.top, DSSpace.s200).dsShellMeasurement("person-name")
            Group {
                if edit.field == .about {
                    DSInPlaceTextEditor(text: $aboutDraft, style: DSType.body.documentType, color: .textBody,
                                          placeholder: "Add a description…", limit: PersonFieldLimit.about,
                                          accessibilityName: "Add a description…",
                                          tryCommit: { text, kind in commit(.about, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.about, ownerID: ownerID, token: token) })
                } else {
                    Text(person.about ?? "Add a description…").dsText(.body)
                        .foregroundStyle((person.about == nil ? DSColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .dsEditTrigger("Edit description") { begin(.about, person.about) }
                }
            }.padding(.top, DSSpace.s050).dsShellMeasurement("person-about")
        }
    }
    private var photoItems: [DSGlassMenuItem] {
        var items = [DSGlassMenuItem(id: "photo-change", title: person.photo == nil ? "Add photo…" : "Change photo…", icon: .objectImage) {
            choosePhoto()
        }]
        if person.photo != nil {
            items.append(DSGlassMenuItem(id: "photo-remove", title: "Remove photo", icon: .trash2) { people.setPhoto(nil, for: person.id) })
        }
        return items
    }
    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let id = person.id
        // Reading, decoding and shrinking a camera photo took the main thread for
        // 100+ ms; the store's own pass over the 256 px JPEG is then cheap.
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                if let jpeg = try? PersonPhoto.jpeg(data) { return jpeg }
                // As before: a file AppKit can't open is ignored; one it opens but ImageIO
                // can't shrink goes to the store, which reports why it was refused.
                return NSImage(data: data) == nil ? nil : data
            }.value
            guard let prepared else { return }
            people.setPhoto(prepared, for: id)
        }
    }
    @ViewBuilder private var feed: some View {
        let days = people.days(for: person.id)
        if days.isEmpty {
            DSEmptyState(title: "No meetings yet", detail: "Meetings with \(person.displayName) will appear here.",
                           lucide: "calendar", layout: .stacked).padding(.top, DSSpace.s400).dsShellMeasurement("person-feed-empty")
        } else {
            LazyVStack(alignment: .leading, spacing: DSPeopleMetrics.feedGroupGap) {
                ForEach(days) { day in
                    VStack(alignment: .leading, spacing: DSSpace.s025) {
                        DSGroupLabel(title: people.dayLabel(day.date))
                        ForEach(day.meetings) { meeting in
                            DSNoteRow(meeting: meeting, time: people.time(meeting.start)) { openMeeting(meeting.id) }
                        }
                    }
                }
            }
        }
    }
    private func begin(_ field: PersonEditField, _ value: String?) {
        if let current = edit.field, current != field {
            let currentText = current == .name ? nameDraft : aboutDraft
            guard commit(current, ownerID: edit.ownerID ?? person.id, token: edit.token, text: currentText, kind: .blur) else { return }
        }
        people.clearError()
        let initial = value ?? ""
        if field == .name { nameDraft = initial } else { aboutDraft = initial }
        edit.begin(field, ownerID: person.id, base: initial)
    }
    private func cancel(_ field: PersonEditField, ownerID: UUID, token: UUID) {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return }
        edit.clear(); people.clearError()
    }
    private func flushOnLeave(ownerID: UUID) {
        if let field = edit.field, edit.ownerID == ownerID, edit.refused != field {
            _ = save(field, ownerID: ownerID, text: field == .name ? nameDraft : aboutDraft)
        }
        edit.clear()
    }
    @discardableResult private func save(_ field: PersonEditField, ownerID: UUID, text: String) -> Bool {
        switch field {
        case .name: return text == edit.base || people.setName(text, for: ownerID, originalName: edit.base)
        case .about: return text == edit.base || people.setAbout(text, for: ownerID)
        case .role: return true
        }
    }
    @discardableResult private func commit(_ field: PersonEditField, ownerID: UUID, token: UUID, text: String, kind: DSInPlaceTextEditor.CommitKind) -> Bool {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return true }
        if kind == .blur, edit.refused == field { edit.clear(); return true }
        // Refused: keep the field open with the typed text and the reason shows.
        guard save(field, ownerID: ownerID, text: text) else { edit.refused = field; return false }
        edit.clear(); return true
    }
}

/// Right column: Properties (Label, Company, Role, Email: general to specific) and
/// Meetings (first, last, next, total).
struct PersonSidebar: View {
    @Bindable var people: PeopleModel
    var companies: CompaniesModel? = nil
    let person: Person
    @State private var editing: PersonEditField?
    @State private var draft = ""
    @State private var labelMenu = false
    @State private var companyMenu = false
    @Environment(\.dsSpaces) private var spaces
    var body: some View {
        let stats = people.stats(for: person.id)
        let label = companies?.label(person.labelID)
        let company = companies?.company(person.companyID)
        VStack(alignment: .leading, spacing: DSNoteSidebarMetrics.cardGap) {
            DSSidebarCard {
                DSSidebarCardHeader(title: "Properties")
                DSProperty(label: "Label", spokenValue: label?.name ?? "No label", open: $labelMenu) {
                    if let label {
                        HStack(spacing: DSSpace.s075) {
                            DSLabelIcon(label: label)
                            Text(label.name).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                        }
                    } else { DSPersonEmptyValue(title: "Add label") { DSLucideIcon(name: "tag", size: DSSize.iconMd) } }
                } picker: {
                    DSLabelMenu(labels: companies?.labels ?? [], selected: person.labelID) { choice in
                        labelMenu = false; people.setLabel(choice, for: person.id)
                    }
                }.dsShellMeasurement("person-label")
                DSProperty(label: "Company", spokenValue: company?.displayName ?? "No company", open: $companyMenu) {
                    if let company {
                        HStack(spacing: DSSpace.s075) {
                            DSCompanyLogo(company: company, size: DSCompaniesMetrics.smallLogo)
                            Text(company.displayName).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1).truncationMode(.tail)
                        }
                    } else { DSPersonEmptyValue(title: "Add company") { DSLucideIcon(name: "building-2", size: DSSize.iconMd) } }
                } picker: {
                    DSCompanyMenu(companies: companies?.pickerCompanies ?? [], selected: person.companyID) { choice in
                        companyMenu = false; companies?.setCompany(choice, for: person.id)
                    }
                }.dsShellMeasurement("person-company")
                textProperty("Role", field: .role, value: person.role, empty: "Add role", glyph: "briefcase")
                // Ordered general to specific, after Role.
                if let spaces { PersonSpaceRow(spaces: spaces, personID: person.id) }
                if let email = person.contactEmail {
                    DSPersonProperty(label: "Email") {
                        Text(email).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                    }.dsShellMeasurement("person-email")
                }
            }.dsShellMeasurement("person-properties")
            DSSidebarCard {
                DSSidebarCardHeader(title: "Meetings")
                statRow("First met", stats.first.map(people.shortDate))
                statRow("Last met", stats.last.map(people.shortDate))
                DSPersonProperty(label: "Next") {
                    Text(stats.next.map(people.nextLabel) ?? "No upcoming").dsText(.footnote)
                        .foregroundStyle((stats.next == nil ? DSColor.textSecondary : .textBody).color).lineLimit(1)
                }
                statRow("Total", stats.total > 0 ? PeopleModel.totalLine(stats) : nil)
            }.dsShellMeasurement("person-meetings")
        }
        .frame(width: DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing, alignment: .topLeading)
        .onChange(of: person.id) { _, _ in editing = nil }
    }
    private struct PersonSpaceRow: View {
        let spaces: SpacesModel
        let personID: UUID
        var body: some View { if spaces.hasSpaces { DSPersonSpaceProperty(spaces: spaces, personID: personID) } }
    }
    @ViewBuilder private func statRow(_ label: String, _ value: String?) -> some View {
        if let value {
            DSPersonProperty(label: label) {
                Text(value).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
            }
        }
    }
    private func textProperty(_ label: String, field: PersonEditField, value: String?, empty: String, glyph: String) -> some View {
        DSPersonProperty(label: label) {
            if editing == field {
                DSInlineEditField(text: $draft, placeholder: empty, limit: PersonFieldLimit.text, commit: { commit(field) }, cancel: { editing = nil })
            } else {
                DSInlineButton(action: { draft = value ?? ""; editing = field }) {
                    if let value { Text(value).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1).truncationMode(.tail) }
                    else { DSPersonEmptyValue(title: empty) { DSLucideIcon(name: glyph, size: DSSize.iconMd) } }
                }.accessibilityLabel(value.map { label + ", " + $0 } ?? empty)
            }
        }.dsShellMeasurement("person-" + label.lowercased())
    }
    private func commit(_ field: PersonEditField) {
        guard editing == field else { return }
        editing = nil
        switch field {
        case .role: if draft != (person.role ?? ""), !people.setRole(draft, for: person.id) { editing = .role }
        case .name, .about: break
        }
    }
}
