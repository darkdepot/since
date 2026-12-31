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
                DSErrorBanner(title: "Cannot load companies", detail: error, retry: companies.retryLoad).padding(.bottom, DSSpace.s200)
            }
            if rows.isEmpty {
                if companies.rowsLoaded { DSEmptyPlacement {
                    DSEmptyState(title: "No companies yet", detail: "People with a work email join their company here.", lucide: "building-2")
                } }
            } else {
                DSCompaniesTableHeader(sort: $companies.sort)
                LazyVStack(alignment: .leading, spacing: .zero) {
                    ForEach(rows) { row in
                        DSCompanyListRow(row: row, lastMet: row.lastMet.map(companies.relative) ?? "",
                                           exactDate: row.lastMet.map(companies.exactDate) ?? "") { companies.open(row.company.id) }
                    }
                }.padding(.top, DSSpace.s050)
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
        DSNotePage(back: {}, scrollIdentity: company.id,
                     sidebar: AnyView(CompanySidebar(companies: companies, company: company, openPerson: openPerson)),
                     topBar: AnyView(DSCompanyTopBar(company: company, canDelete: companies.isLoaded(company.id) && people.isEmpty,
                                                       collapsed: collapsed, fullScreen: fullScreen, back: companies.showList,
                                                       delete: { confirmDelete = true }))) {
            CompanyColumn(companies: companies, company: company, openMeeting: openMeeting)
        }
        .overlay {
            DSModal(confirmDelete ? company : nil) { company in
                CompanyDeleteOverlay(name: company.displayName, domains: company.domains.count, cancel: { confirmDelete = false }) {
                    confirmDelete = false
                    companies.delete(company.id)
                }
            }
        }
    }
}

/// Delete an empty company (its domains go with it).
struct CompanyDeleteOverlay: View {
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
        DSConfirmDialog(title: "Delete company “\(name)”?", message: Self.message(domains: domains), confirmTitle: "Delete company",
                          label: "Delete company", width: DSCompaniesMetrics.deleteDialogWidth, identifier: "company-delete",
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
                DSErrorBanner(title: "Cannot load companies", detail: error, retry: companies.retryLoad).padding(.bottom, DSSpace.s250)
            }
            header
            DSInlineError(message: companies.editError).padding(.top, DSSpace.s100)
            DSNarrowPanelSlot()
            feed.padding(.top, DSPeopleMetrics.headerToFeed)
        }
        .onChange(of: company.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: nameDraft) { _, _ in if edit.refused == .name { edit.refused = nil; companies.clearError() } }
        .onChange(of: descriptionDraft) { _, _ in if edit.refused == .description { edit.refused = nil; companies.clearError() } }
    }
    private var header: some View {
        let ownerID = company.id, token = edit.token
        return VStack(alignment: .leading, spacing: .zero) {
            // As the person photo: a click opens Change logo… / Remove logo.
            DSPageIconButton(label: company.hasLogo ? "Change logo" : "Add logo", open: logoMenu, action: { logoMenu.toggle() }) {
                DSCompanyLogo(company: company, size: DSCompaniesMetrics.headerLogo)
            }
                .dsGlassMenu(isPresented: $logoMenu, width: DSPeopleMetrics.photoMenuWidth, items: logoItems,
                               label: "Logo", alignment: .leading)
                .dsShellMeasurement("company-logo")
            Group {
                if edit.field == .name {
                    DSInPlaceTextEditor(text: $nameDraft, style: DSType.docTitle, color: .textPrimary,
                                          placeholder: company.domains.first ?? "Company name", limit: CompanyFieldLimit.name,
                                          accessibilityName: "Company name",
                                          tryCommit: { text, kind in commit(.name, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.name, ownerID: ownerID, token: token) })
                } else {
                    Text(company.displayName).dsDocumentText(DSType.docTitle).foregroundStyle(DSColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .dsEditTrigger("Rename") { begin(.name, company.name) }
                }
            }.padding(.top, DSSpace.s200).dsShellMeasurement("company-name")
            Group {
                if edit.field == .description {
                    DSInPlaceTextEditor(text: $descriptionDraft, style: DSType.body.documentType, color: .textBody,
                                          placeholder: "Add a description…", limit: CompanyFieldLimit.description,
                                          accessibilityName: "Add a description…",
                                          tryCommit: { text, kind in commit(.description, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.description, ownerID: ownerID, token: token) })
                } else {
                    Text(company.description.isEmpty ? "Add a description…" : company.description).dsText(.body)
                        .foregroundStyle((company.description.isEmpty ? DSColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .dsEditTrigger("Edit description") { begin(.description, company.description) }
                }
            }.padding(.top, DSSpace.s050).dsShellMeasurement("company-description")
        }
    }
    @ViewBuilder private var feed: some View {
        let days = companies.days(for: company.id)
        if days.isEmpty {
            if companies.isLoaded(company.id) {
                DSEmptyState(title: "No meetings yet", detail: "Meetings with people from \(company.displayName) will appear here.",
                               lucide: "calendar", layout: .stacked).padding(.top, DSSpace.s400).dsShellMeasurement("company-feed-empty")
            }
        } else {
            LazyVStack(alignment: .leading, spacing: DSPeopleMetrics.feedGroupGap) {
                ForEach(days) { day in
                    VStack(alignment: .leading, spacing: DSSpace.s025) {
                        DSGroupLabel(title: companies.dayLabel(day.date))
                        ForEach(day.meetings) { meeting in
                            DSNoteRow(meeting: meeting, time: companies.time(meeting.start),
                                        people: companies.avatars(card: meeting.id, company: company.id)) { openMeeting(meeting.id) }
                        }
                    }
                }
            }
        }
    }
    private var logoItems: [DSGlassMenuItem] {
        var items = [DSGlassMenuItem(id: "logo-change", title: "Change logo…", icon: .objectImage) { chooseLogo() }]
        if company.hasLogo {
            items.append(DSGlassMenuItem(id: "logo-remove", title: "Remove logo", icon: .trash2) { companies.setLogo(nil, for: company.id) })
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
    @discardableResult private func commit(_ field: CompanyEditField, ownerID: UUID, token: UUID, text: String, kind: DSInPlaceTextEditor.CommitKind) -> Bool {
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
        VStack(alignment: .leading, spacing: DSNoteSidebarMetrics.cardGap) {
            DSSidebarCard {
                DSSidebarCardHeader(title: "Properties")
                DSPersonProperty(label: "Domain") {
                    if editing {
                        HStack(spacing: DSSpace.s075) {
                            DSCompanyLogo(company: company, size: DSCompaniesMetrics.smallLogo)
                            DSInlineEditField(text: $draft, placeholder: "acme.com", limit: 253, commit: commit, cancel: { editing = false })
                        }
                    } else {
                        DSInlineButton(action: { draft = company.domains.first ?? ""; editing = true }) {
                            if let domain = company.domains.first {
                                HStack(spacing: DSSpace.s075) {
                                    DSCompanyLogo(company: company, size: DSCompaniesMetrics.smallLogo)
                                    Text(domain).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1).truncationMode(.middle)
                                }
                            } else { DSPersonEmptyValue(title: "Add domain") { DSLucideIcon(name: "globe", size: DSSize.iconMd) } }
                        }.accessibilityLabel(company.domains.first.map { "Domain, " + $0 } ?? "Add domain")
                    }
                }.help("People with this email domain join the company").dsShellMeasurement("company-domain")
            }.dsShellMeasurement("company-properties")
            if !people.isEmpty {
                DSSidebarCard {
                    HStack(spacing: DSSpace.s075) {
                        Text("People").dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
                        Text("\(people.count)").dsText(.footnote).foregroundStyle(DSColor.textTertiary.color)
                        Spacer(minLength: 0)
                        Text("Meetings").dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                    }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
                        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                    ForEach(people) { row in
                        DSCompanyPersonRow(row: row) { openPerson(row.person.id) }
                    }
                }.dsShellMeasurement("company-people")
            }
        }
        .frame(width: DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing, alignment: .topLeading)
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
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Labels",
                                   detail: "Labels you put on people: on their page, in the People list or through the agent. Since never adds one on its own.")
            DSSettingsCard {
                VStack(alignment: .leading, spacing: .zero) {
                    HStack {
                        Spacer(minLength: 0)
                        Text("People").dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
                            .padding(.trailing, DSSpace.s200 + DSSize.controlSm + DSSpace.s100)
                    }.frame(height: DSSize.controlSm)
                    ForEach(companies.labels) { label in row(label, count: counts[label.id] ?? 0) }
                    DSCardDivider(inset: DSSpace.s150).padding(.vertical, DSSpace.s050)
                    Button {
                        companies.clearError()
                        if let id = companies.addLabel(), let label = companies.label(id) {
                            DSEditClickPoint.clear()
                            startRename(label)
                        }
                    } label: {
                        HStack(spacing: DSSpace.s125) {
                            DSLucideIcon(name: "plus", size: DSSize.iconMd).foregroundStyle(DSColor.textSecondary.color)
                            Text("Add label").dsText(.body).foregroundStyle(DSColor.textSecondary.color)
                            Spacer(minLength: 0)
                        }.padding(.horizontal, DSSpace.s200).frame(height: DSCompaniesMetrics.labelRow).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Add label").dsShellMeasurement("labels-add")
                }.padding(DSSpace.s075)
            }
            DSInlineError(message: companies.labelRenameErrorID == nil ? companies.editError : nil)
        }
        .padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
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
            HStack(spacing: DSSpace.s125) {
                Button { lookFor = label.id } label: { DSLabelIcon(label: label).frame(width: DSSize.iconMd, height: DSSize.iconMd).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Icon and color of " + label.name)
                    .dsPopover(isPresented: Binding(get: { lookFor == label.id }, set: { if !$0 { lookFor = nil } }), constrainToWindow: true) {
                        DSLabelLookPicker(label: label) { icon, color in companies.setLabelLook(label.id, icon: icon, color: color) }
                    }
                if edit.field == .name && edit.ownerID == label.id {
                    let ownerID = label.id, token = edit.token
                    DSInPlaceTextEditor(text: $draft, style: DSType.body.documentType, color: .textPrimary,
                                          placeholder: "Label name", limit: 60, accessibilityName: "Label name",
                                          tryCommit: { text, kind in commitRename(ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancelRename(ownerID: ownerID, token: token) })
                        .id(token)
                } else {
                    Text(label.name).dsText(.body).foregroundStyle(DSColor.textPrimary.color).lineLimit(1).truncationMode(.tail)
                        .dsEditTrigger("Rename") { startRename(label) }
                        .dsShellMeasurement("label-name-" + label.name.lowercased())
                    Spacer(minLength: 0)
                }
                Text(count > 0 ? "\(count)" : "").dsText(.caption).monospacedDigit().foregroundStyle(DSColor.textSecondary.color)
                DSButton(variant: .ghost, size: .sm, icon: .actionMore, active: menuFor == label.id) { menuFor = label.id }
                    .opacity(active ? 1 : 0).accessibilityLabel("Actions for " + label.name)
                    .dsPopover(isPresented: Binding(get: { menuFor == label.id }, set: { if !$0 { menuFor = nil } }), constrainToWindow: true) {
                        DSLucideMenu(items: [
                            .init(id: "rename", title: "Rename", icon: "pencil") { DSEditClickPoint.clear(); startRename(label) },
                            .init(id: "look", title: "Icon and color", icon: "smile") { lookFor = label.id },
                            .init(id: "delete", title: "Delete label…", icon: "trash-2", separated: true) { lookFor = nil; companies.pendingLabelDeletion = label.id }
                        ], label: "Label actions") { menuFor = nil }
                    }
            }
            .padding(.leading, DSSpace.s200).padding(.trailing, DSSpace.s100).padding(.vertical, DSSpace.s075)
            .frame(minHeight: DSCompaniesMetrics.labelRow)
            .background(active ? DSColor.bgHover.color : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
            .onHover { inside in if inside { hovered = label.id } else if hovered == label.id { hovered = nil } }
            .accessibilityElement(children: .contain).accessibilityLabel(label.name + (count > 0 ? ", " + CountFormat.people(count) : ""))
            // The More button shows on hover only; VoiceOver reaches the same actions on the row.
            .accessibilityAction(named: "Rename") { DSEditClickPoint.clear(); startRename(label) }
            .accessibilityAction(named: "Icon and color") { lookFor = label.id }
            .accessibilityAction(named: "Delete label…") { lookFor = nil; menuFor = nil; companies.pendingLabelDeletion = label.id }
            .dsShellMeasurement("label-row-" + label.name.lowercased())
            if companies.labelRenameErrorID == label.id, let error = companies.editError {
                DSInlineError(message: error, style: .caption)
                    .padding(.leading, DSSpace.s200).padding(.trailing, DSSpace.s100).padding(.bottom, DSSpace.s075)
                    .dsShellMeasurement("label-rename-error-" + label.name.lowercased())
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
    private func commitRename(ownerID: UUID, token: UUID, text: String, kind: DSInPlaceTextEditor.CommitKind) -> Bool {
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
