import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Companies list: plain table sorted by the latest meeting; no toolbar controls.
struct CompaniesListScreen: View {
    @Bindable var companies: CompaniesModel
    var body: some View {
        let rows = companies.rows
        VStack(alignment: .leading, spacing: .zero) {
            // A stopped observation says so instead of freezing on old rows.
            if let error = companies.loadError {
                MeetErrorBanner(title: "Cannot load companies", detail: error, retry: companies.retryLoad).padding(.bottom, MeetSpace.s200)
            }
            if rows.isEmpty {
                if companies.rowsLoaded { MeetEmptyPlacement {
                    MeetEmptyState(title: "No companies yet", detail: "People with a work email join their company here.", lucide: "building-2")
                } }
            } else {
                MeetCompaniesTableHeader(sort: $companies.sort)
                LazyVStack(alignment: .leading, spacing: .zero) {
                    ForEach(rows) { row in
                        MeetCompanyListRow(row: row, lastMet: row.lastMet.map(companies.relative) ?? "",
                                           exactDate: row.lastMet.map(companies.exactDate) ?? "") { companies.open(row.company.id) }
                    }
                }.padding(.top, MeetSpace.s050)
            }
        }
    }
}

/// Company detail page: app sidebar stays, crumbs in the top bar, logo + name + description and the
/// people's meetings in the column, Properties (Domain) and People cards on the right.
struct CompanyPageScreen: View {
    @Bindable var companies: CompaniesModel
    let company: CompanyRecord
    var collapsed = false
    var fullScreen = false
    var openMeeting: (UUID) -> Void = { _ in }
    var openPerson: (UUID) -> Void = { _ in }
    @State private var confirmDelete = false
    var body: some View {
        let people = companies.peopleRows(company.id)
        MeetNotePage(back: {}, scrollIdentity: company.id,
                     sidebar: AnyView(CompanySidebar(companies: companies, company: company, openPerson: openPerson)),
                     topBar: AnyView(MeetCompanyTopBar(company: company, canDelete: companies.isLoaded(company.id) && people.isEmpty,
                                                       collapsed: collapsed, fullScreen: fullScreen, back: companies.showList,
                                                       delete: { confirmDelete = true }))) {
            CompanyColumn(companies: companies, company: company, openMeeting: openMeeting)
        }
        .overlay {
            MeetModal(confirmDelete ? company : nil) { company in
                MeetCompanyDeleteOverlay(name: company.displayName, domains: company.domains.count, cancel: { confirmDelete = false }) {
                    confirmDelete = false
                    companies.delete(company.id)
                }
            }
        }
    }
}

/// Delete an empty company (its domains go with it).
struct MeetCompanyDeleteOverlay: View {
    let name: String
    var domains = 0
    var cancel: () -> Void = {}
    var delete: () -> Void = {}
    static func message(domains: Int) -> String {
        switch domains {
        case 0: return "It has no people. This can’t be undone."
        case 1: return "It has no people. Its domain goes with it; a new person from that domain creates the company again."
        default: return "It has no people. Its domains go with it; a new person from one of them creates a company again."
        }
    }
    var body: some View {
        MeetConfirmDialog(title: "Delete company “\(name)”?", message: Self.message(domains: domains), confirmTitle: "Delete company",
                          label: "Delete company", width: MeetCompaniesMetrics.deleteDialogWidth, identifier: "company-delete",
                          cancel: cancel, confirm: delete)
    }
}

enum CompanyEditField: Hashable { case name, description, domain }

struct CompanyColumn: View {
    @Bindable var companies: CompaniesModel
    let company: CompanyRecord
    var openMeeting: (UUID) -> Void
    @State private var edit = InPlaceEditSession<CompanyEditField>()
    @State private var nameDraft = ""
    @State private var descriptionDraft = ""
    @State private var logoMenu = false
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            if let error = companies.loadError {
                MeetErrorBanner(title: "Cannot load companies", detail: error, retry: companies.retryLoad).padding(.bottom, MeetSpace.s250)
            }
            header
            MeetInlineError(message: companies.editError).padding(.top, MeetSpace.s100)
            MeetNarrowPanelSlot()
            feed.padding(.top, MeetPeopleMetrics.headerToFeed)
        }
        .onChange(of: company.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: nameDraft) { _, _ in if edit.refused == .name { edit.refused = nil; companies.clearError() } }
        .onChange(of: descriptionDraft) { _, _ in if edit.refused == .description { edit.refused = nil; companies.clearError() } }
    }
    private var header: some View {
        let ownerID = company.id, token = edit.token
        return VStack(alignment: .leading, spacing: .zero) {
            // As the person photo: a click opens Change logo… / Remove logo.
            MeetPageIconButton(label: company.hasLogo ? "Change logo" : "Add logo", open: logoMenu, action: { logoMenu.toggle() }) {
                MeetCompanyLogo(company: company, size: MeetCompaniesMetrics.headerLogo)
            }
                .meetGlassMenu(isPresented: $logoMenu, width: MeetPeopleMetrics.photoMenuWidth, items: logoItems,
                               label: "Logo", alignment: .leading)
                .meetShellMeasurement("company-logo")
            Group {
                if edit.field == .name {
                    MeetInPlaceTextEditor(text: $nameDraft, style: MeetType.docTitle, color: .textPrimary,
                                          placeholder: company.domains.first ?? "Company name", limit: CompanyFieldLimit.name,
                                          accessibilityName: "Company name",
                                          tryCommit: { text, kind in commit(.name, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.name, ownerID: ownerID, token: token) })
                } else {
                    Text(company.displayName).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .meetEditTrigger("Rename") { begin(.name, company.name) }
                }
            }.padding(.top, MeetSpace.s200).meetShellMeasurement("company-name")
            Group {
                if edit.field == .description {
                    MeetInPlaceTextEditor(text: $descriptionDraft, style: MeetType.body.documentType, color: .textBody,
                                          placeholder: "Add a description…", limit: CompanyFieldLimit.description,
                                          accessibilityName: "Add a description…",
                                          tryCommit: { text, kind in commit(.description, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.description, ownerID: ownerID, token: token) })
                } else {
                    Text(company.description.isEmpty ? "Add a description…" : company.description).meetText(.body)
                        .foregroundStyle((company.description.isEmpty ? MeetColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .meetEditTrigger("Edit description") { begin(.description, company.description) }
                }
            }.padding(.top, MeetSpace.s050).meetShellMeasurement("company-description")
        }
    }
    @ViewBuilder private var feed: some View {
        let days = companies.days(for: company.id)
        if days.isEmpty {
            if companies.isLoaded(company.id) {
                MeetEmptyState(title: "No meetings yet", detail: "Meetings with people from \(company.displayName) will appear here.",
                               lucide: "calendar", layout: .stacked).padding(.top, MeetSpace.s400).meetShellMeasurement("company-feed-empty")
            }
        } else {
            LazyVStack(alignment: .leading, spacing: MeetPeopleMetrics.feedGroupGap) {
                ForEach(days) { day in
                    VStack(alignment: .leading, spacing: MeetSpace.s025) {
                        MeetGroupLabel(title: companies.dayLabel(day.date))
                        ForEach(day.meetings) { meeting in
                            MeetNoteRow(meeting: meeting, time: companies.time(meeting.start),
                                        people: companies.avatars(card: meeting.id, company: company.id)) { openMeeting(meeting.id) }
                        }
                    }
                }
            }
        }
    }
    private var logoItems: [MeetGlassMenuItem] {
        var items = [MeetGlassMenuItem(id: "logo-change", title: "Change logo…", icon: .objectImage) { chooseLogo() }]
        if company.hasLogo {
            items.append(MeetGlassMenuItem(id: "logo-remove", title: "Remove logo", icon: .trash2) { companies.setLogo(nil, for: company.id) })
        }
        return items
    }
    private func chooseLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let id = company.id
        // Read, decode and shrink off the main thread, as the person photo.
        Task {
            let prepared = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? PersonPhoto.logo(data)
            }.value
            guard let prepared else { return }
            companies.setLogo(prepared, for: id)
        }
    }
    private func begin(_ field: CompanyEditField, _ value: String) {
        if let current = edit.field, current != field {
            let currentText = current == .name ? nameDraft : descriptionDraft
            guard commit(current, ownerID: edit.ownerID ?? company.id, token: edit.token, text: currentText, kind: .blur) else { return }
        }
        companies.clearError()
        if field == .name { nameDraft = value } else { descriptionDraft = value }
        edit.begin(field, ownerID: company.id, base: value)
    }
    private func cancel(_ field: CompanyEditField, ownerID: UUID, token: UUID) {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return }
        edit.clear(); companies.clearError()
    }
    private func flushOnLeave(ownerID: UUID) {
        if let field = edit.field, edit.ownerID == ownerID, edit.refused != field {
            _ = save(field, ownerID: ownerID, text: field == .name ? nameDraft : descriptionDraft)
        }
        edit.clear(); companies.clearError()
    }
    @discardableResult private func save(_ field: CompanyEditField, ownerID: UUID, text: String) -> Bool {
        switch field {
        case .name: return text == edit.base || companies.setName(text, for: ownerID)
        case .description: return text == edit.base || companies.setDescription(text, for: ownerID)
        case .domain: return true
        }
    }
    @discardableResult private func commit(_ field: CompanyEditField, ownerID: UUID, token: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return true }
        if kind == .blur, edit.refused == field { edit.clear(); return true }
        // Refused (a taken name, say): keep the field open with the typed text.
        guard save(field, ownerID: ownerID, text: text) else { edit.refused = field; return false }
        edit.clear(); return true
    }
}

/// Right column: Properties (one Domain row) and People (photos, roles, meeting counts).
struct CompanySidebar: View {
    @Bindable var companies: CompaniesModel
    let company: CompanyRecord
    var openPerson: (UUID) -> Void
    @State private var editing = false
    @State private var draft = ""
    var body: some View {
        let people = companies.peopleRows(company.id)
        VStack(alignment: .leading, spacing: MeetNoteSidebarMetrics.cardGap) {
            MeetSidebarCard {
                MeetSidebarCardHeader(title: "Properties")
                MeetPersonProperty(label: "Domain") {
                    if editing {
                        HStack(spacing: MeetSpace.s075) {
                            MeetCompanyLogo(company: company, size: MeetCompaniesMetrics.smallLogo)
                            MeetInlineEditField(text: $draft, placeholder: "acme.com", limit: 253, commit: commit, cancel: { editing = false })
                        }
                    } else {
                        MeetInlineButton(action: { draft = company.domains.first ?? ""; editing = true }) {
                            if let domain = company.domains.first {
                                HStack(spacing: MeetSpace.s075) {
                                    MeetCompanyLogo(company: company, size: MeetCompaniesMetrics.smallLogo)
                                    Text(domain).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1).truncationMode(.middle)
                                }
                            } else { MeetPersonEmptyValue(title: "Add domain") { MeetLucideIcon(name: "globe", size: MeetSize.iconMd) } }
                        }.accessibilityLabel(company.domains.first.map { "Domain, " + $0 } ?? "Add domain")
                    }
                }.help("People with this email domain join the company").meetShellMeasurement("company-domain")
            }.meetShellMeasurement("company-properties")
            if !people.isEmpty {
                MeetSidebarCard {
                    HStack(spacing: MeetSpace.s075) {
                        Text("People").meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
                        Text("\(people.count)").meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                        Spacer(minLength: 0)
                        Text("Meetings").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                    }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
                        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                    ForEach(people) { row in
                        MeetCompanyPersonRow(row: row) { openPerson(row.person.id) }
                    }
                }.meetShellMeasurement("company-people")
            }
        }
        .frame(width: MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing, alignment: .topLeading)
        .onChange(of: company.id) { _, _ in editing = false }
    }
    private func commit() {
        guard editing else { return }
        editing = false
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != (company.domains.first ?? ""),
           !companies.setDomain(draft, for: company.id) { editing = true }
    }
}

/// Settings › Labels.
struct LabelsSettingsScreen: View {
    private enum EditField: Hashable { case name }
    @Bindable var companies: CompaniesModel
    @State private var edit = InPlaceEditSession<EditField>()
    @State private var refusedDraft: String?
    @State private var draft = ""
    @State private var menuFor: UUID?
    @State private var lookFor: UUID?
    @State private var hovered: UUID?
    var body: some View {
        let counts = companies.labelCounts
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Labels",
                                   detail: "Labels you put on people: on their page, in the People list or through the agent. Since never adds one on its own.")
            MeetSettingsCard {
                VStack(alignment: .leading, spacing: .zero) {
                    HStack {
                        Spacer(minLength: 0)
                        Text("People").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
                            .padding(.trailing, MeetSpace.s200 + MeetSize.controlSm + MeetSpace.s100)
                    }.frame(height: MeetSize.controlSm)
                    ForEach(companies.labels) { label in row(label, count: counts[label.id] ?? 0) }
                    MeetCardDivider(inset: MeetSpace.s150).padding(.vertical, MeetSpace.s050)
                    Button {
                        companies.clearError()
                        if let id = companies.addLabel(), let label = companies.label(id) {
                            MeetEditClickPoint.clear()
                            startRename(label)
                        }
                    } label: {
                        HStack(spacing: MeetSpace.s125) {
                            MeetLucideIcon(name: "plus", size: MeetSize.iconMd).foregroundStyle(MeetColor.textSecondary.color)
                            Text("Add label").meetText(.body).foregroundStyle(MeetColor.textSecondary.color)
                            Spacer(minLength: 0)
                        }.padding(.horizontal, MeetSpace.s200).frame(height: MeetCompaniesMetrics.labelRow).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Add label").meetShellMeasurement("labels-add")
                }.padding(MeetSpace.s075)
            }
            MeetInlineError(message: companies.labelRenameErrorID == nil ? companies.editError : nil)
        }
        .padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
        .onAppear { if companies.labelRenameErrorID == nil { companies.clearError() } }
        .onDisappear { companies.clearError() }
        .onChange(of: draft) { _, new in
            if edit.refused == .name, let refusedDraft, new != refusedDraft {
                edit.refused = nil; self.refusedDraft = nil; companies.clearError()
            }
        }
        .onChange(of: companies.labelRenameErrorID) { old, new in
            if let old, new == nil, edit.refused == .name, edit.ownerID == old { edit.clear(); refusedDraft = nil }
        }
    }
    private func row(_ label: LabelRecord, count: Int) -> some View {
        let active = hovered == label.id || menuFor == label.id || lookFor == label.id
        return VStack(alignment: .leading, spacing: .zero) {
            HStack(spacing: MeetSpace.s125) {
                Button { lookFor = label.id } label: { MeetLabelIcon(label: label).frame(width: MeetSize.iconMd, height: MeetSize.iconMd).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Icon and color of " + label.name)
                    .meetPopover(isPresented: Binding(get: { lookFor == label.id }, set: { if !$0 { lookFor = nil } }), constrainToWindow: true) {
                        MeetLabelLookPicker(label: label) { icon, color in companies.setLabelLook(label.id, icon: icon, color: color) }
                    }
                if edit.field == .name && edit.ownerID == label.id {
                    let ownerID = label.id, token = edit.token
                    MeetInPlaceTextEditor(text: $draft, style: MeetType.body.documentType, color: .textPrimary,
                                          placeholder: "Label name", limit: 60, accessibilityName: "Label name",
                                          tryCommit: { text, kind in commitRename(ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancelRename(ownerID: ownerID, token: token) })
                        .id(token)
                } else {
                    Text(label.name).meetText(.body).foregroundStyle(MeetColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                        .meetEditTrigger("Rename") { startRename(label) }
                        .meetShellMeasurement("label-name-" + label.name.lowercased())
                    Spacer(minLength: 0)
                }
                Text(count > 0 ? "\(count)" : "").meetText(.caption).monospacedDigit().foregroundStyle(MeetColor.textSecondary.color)
                MeetButton(variant: .ghost, size: .sm, icon: .actionMore, active: menuFor == label.id) { menuFor = label.id }
                    .opacity(active ? 1 : 0).accessibilityLabel("Actions for " + label.name)
                    .meetPopover(isPresented: Binding(get: { menuFor == label.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                        MeetLucideMenu(items: [
                            .init(id: "rename", title: "Rename", icon: "pencil") { MeetEditClickPoint.clear(); startRename(label) },
                            .init(id: "look", title: "Icon and color", icon: "smile") { lookFor = label.id },
                            .init(id: "delete", title: "Delete label…", icon: "trash-2", separated: true) { lookFor = nil; companies.pendingLabelDeletion = label.id }
                        ], label: "Label actions") { menuFor = nil }
                    }
            }
            .padding(.leading, MeetSpace.s200).padding(.trailing, MeetSpace.s100).padding(.vertical, MeetSpace.s075)
            .frame(minHeight: MeetCompaniesMetrics.labelRow)
            .background(active ? MeetColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
            .onHover { inside in if inside { hovered = label.id } else if hovered == label.id { hovered = nil } }
            .accessibilityElement(children: .contain).accessibilityLabel(label.name + (count > 0 ? ", " + MeetCount.people(count) : ""))
            // The More button shows on hover only; VoiceOver reaches the same actions on the row.
            .accessibilityAction(named: "Rename") { MeetEditClickPoint.clear(); startRename(label) }
            .accessibilityAction(named: "Icon and color") { lookFor = label.id }
            .accessibilityAction(named: "Delete label…") { lookFor = nil; menuFor = nil; companies.pendingLabelDeletion = label.id }
            .meetShellMeasurement("label-row-" + label.name.lowercased())
            if companies.labelRenameErrorID == label.id, let error = companies.editError {
                MeetInlineError(message: error, style: .caption)
                    .padding(.leading, MeetSpace.s200).padding(.trailing, MeetSpace.s100).padding(.bottom, MeetSpace.s075)
                    .meetShellMeasurement("label-rename-error-" + label.name.lowercased())
            }
        }
    }
    private func startRename(_ label: LabelRecord) {
        if let ownerID = edit.ownerID, ownerID != label.id, edit.field == .name {
            if edit.refused == .name {
                edit.clear(); refusedDraft = nil; companies.clearError()
            } else if !commitRename(ownerID: ownerID, token: edit.token, text: draft, kind: .blur) {
                return
            }
        }
        refusedDraft = nil
        edit.begin(.name, ownerID: label.id, base: label.name)
        companies.clearError()
        draft = label.name
    }
    private func cancelRename(ownerID: UUID, token: UUID) {
        guard edit.matches(.name, ownerID: ownerID, token: token) else { return }
        edit.clear(); refusedDraft = nil
        companies.clearError()
    }
    @discardableResult
    private func commitRename(ownerID: UUID, token: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
        guard edit.matches(.name, ownerID: ownerID, token: token) else { return true }
        if kind == .blur, edit.refused == .name { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == edit.base {
            edit.clear(); refusedDraft = nil
            if companies.labelRenameErrorID == ownerID { companies.clearError() }
            return true
        }
        if companies.renameLabel(ownerID, to: text) {
            edit.clear(); refusedDraft = nil
            return true
        }
        edit.refused = .name
        refusedDraft = text
        return false
    }
}
