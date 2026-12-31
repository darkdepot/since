import AppKit
import SwiftUI

/// Promises list: View Bar, groups by direction, rows; empty state without tabs.
struct PromisesListScreen: View {
    @Bindable var promises: PromisesModel
    @State private var collapsed: Set<PromiseDirection> = []
    var body: some View {
        // A stopped observation says so instead of freezing on old rows.
        if let error = promises.loadError {
            DSErrorBanner(title: "Cannot load promises", detail: error, retry: promises.retryLoad)
                .padding(.horizontal, DSSpace.s200).padding(.top, DSSpace.s150)
        }
        if !promises.isLoaded {
            // The first value is fetched off the main thread: nothing rather than an empty state.
            Color.clear
        } else if promises.isEmpty {
            DSPromisesEmptyState { promises.startNew() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                // Lazy (PERF-01): only the visible rows exist. An eager stack of 1,500 rows
                // made every update walk all of them for accessibility focus (> 30 s hangs).
                LazyVStack(alignment: .leading, spacing: .zero) {
                    DSPromisesViewBar(tab: $promises.tab, status: $promises.statusFilter)
                    let groups = promises.groups
                    if groups.isEmpty {
                        Text(promises.statusFilter == .closed ? "No closed promises" : "No open promises")
                            .dsText(.footnote).foregroundStyle(DSColor.textTertiary.color)
                            .padding(.horizontal, DSSpace.s150).padding(.top, DSSpace.s200)
                    }
                    ForEach(groups) { group in
                        DSPromiseGroupHeader(direction: group.direction, count: group.promises.count, collapsed: collapsed.contains(group.direction),
                            toggle: { toggle(group.direction) }, add: { promises.startNew(direction: group.direction) })
                        if !collapsed.contains(group.direction) {
                            ForEach(group.promises) { promise in row(promise).dsListRow() }
                        }
                        // The gap under each group (was the group stack's bottom padding).
                        Color.clear.frame(height: DSSpace.s050)
                    }
                }
                // A promise whose status changed slides to its new group.
                .dsListChanges(promises.groups.flatMap { [$0.direction.rawValue] + $0.promises.map(\.id.uuidString) })
                .padding(.horizontal, DSSpace.s100).padding(.bottom, DSSpace.s200)
            }
            .accessibilityIdentifier("promises-list")
        }
    }
    private func row(_ promise: Promise) -> some View {
        DSPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
                       meeting: promises.meeting(promise), counterpart: promises.counterpart(promise),
                       statuses: promises.statuses, open: { promises.open(promise.id) }, setStatus: { promises.setStatus($0, for: promise.id) })
    }
    private func toggle(_ direction: PromiseDirection) {
        if collapsed.contains(direction) { collapsed.remove(direction) } else { collapsed.insert(direction) }
    }
}

/// Promise page beside the app sidebar: crumbs bar, column, Properties and Linear cards.
struct PromisePageScreen: View {
    @Bindable var promises: PromisesModel
    let promise: Promise
    var collapsed = false
    var fullScreen = false
    var body: some View {
        DSNotePage(back: {}, scrollIdentity: promise.id, sidebar: AnyView(PromiseSidebar(promises: promises, promise: promise)),
                     topBar: AnyView(DSPromiseTopBar(title: promise.title, collapsed: collapsed, fullScreen: fullScreen,
                                                       back: promises.showList, menu: PromiseMenu.items(promises, promise)))) {
            PromiseColumn(promises: promises, promise: promise)
        }
    }
}

/// A promise opened from a meeting stays over the meeting.
struct PromiseModalScreen: View {
    @Bindable var promises: PromisesModel
    let promise: Promise
    @State private var moreOpen = false
    var body: some View {
        DSPromiseSheet(width: DSPromisesMetrics.modalWidth, top: DSPromisesMetrics.modalTop, fill: .bgMain, dismiss: promises.dismissModal) {
            VStack(spacing: .zero) {
                header
                ScrollView {
                    HStack(alignment: .top, spacing: .zero) {
                        // The modal keeps its own sidebar beside the column.
                        PromiseColumn(promises: promises, promise: promise).environment(\.dsNarrowPanel, nil)
                            .padding(.horizontal, DSPromisesMetrics.modalGutter).padding(.top, DSSpace.s300).padding(.bottom, DSSpace.s400)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        PromiseSidebar(promises: promises, promise: promise, width: DSPromisesMetrics.modalSidebar - DSSpace.s200)
                            .padding(.trailing, DSSpace.s200).padding(.vertical, DSSpace.s300)
                    }
                }.scrollIndicators(.never)
            }
        }
        .dsShellMeasurement("promise-modal")
    }
    private var header: some View {
        HStack(spacing: DSSpace.s050) {
            if let meeting = promises.meeting(promise) {
                HStack(spacing: DSSpace.s075) {
                    DSBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
                    Text(meeting.title).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).lineLimit(1)
                }.padding(.horizontal, DSSpace.s075)
                DSIconView(icon: .chevronRight, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
            }
            Text("Promises").dsText(.footnoteStrong).foregroundStyle(DSColor.textPrimary.color).padding(.horizontal, DSSpace.s075)
            Spacer(minLength: 0)
            DSPromisesPillButton(title: "Open page", icon: .arrowUpRight, height: DSSize.controlSm, action: promises.openModalAsPage)
            DSButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("More")
                .dsGlassMenu(isPresented: $moreOpen, width: DSGlassMenuMetrics.noteWidth, items: PromiseMenu.items(promises, promise))
            DSPromiseIconButton(icon: .actionClose, size: DSSize.controlSm, label: "Close", action: promises.dismissModal)
                .dsModalShortcut(.cancelAction)
        }.padding(.leading, DSSpace.s150).padding(.trailing, DSSpace.s125)
            .frame(height: DSPromisesMetrics.modalHeader)
            .overlay(alignment: .bottom) { DSColor.borderPanel.color.frame(height: DSBorder.hairline) }
    }
}

enum PromiseMenu {
    @MainActor static func items(_ promises: PromisesModel, _ promise: Promise) -> [DSGlassMenuItem] {
        var items = [DSGlassMenuItem(id: "promise-copy", title: "Copy title", icon: .copy) {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(promise.title, forType: .string)
        }]
        if promise.status.isClosed {
            items.append(DSGlassMenuItem(id: "promise-reopen", title: "Reopen", icon: .refreshCw) { promises.reopen(promise.id) })
        }
        return items
    }
}

/// Column of the page and the window: title and description editable in place, the agent close,
/// «Said at the meeting», Activity with comments.
struct PromiseColumn: View {
    @Bindable var promises: PromisesModel
    let promise: Promise
    @State private var edit = InPlaceEditSession<Field>()
    /// One draft per field: the editor being closed writes its last text into its own draft,
    /// never into the one the next field just opened with.
    @State private var titleDraft = ""
    @State private var descriptionDraft = ""
    private enum Field: Hashable { case title, description }
    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            title
            description.padding(.top, DSSpace.s100)
            // The page's own edits; the New promise sheet over it shows its error itself.
            DSInlineError(message: promises.draft == nil ? promises.editError : nil).padding(.top, DSSpace.s100)
            DSNarrowPanelSlot()
            if let closure = promises.closure(promise) {
                closureCard(closure).padding(.top, DSSpace.s300)
            }
            if let quote = promises.quote(promise) {
                VStack(alignment: .leading, spacing: DSSpace.s100) {
                    Text("Said at the meeting").dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
                    DSPromiseQuoteCard(quote: quote, ownerName: promises.ownerName, meetingDate: quote.meeting.map(promises.meetingDate),
                                         showInTranscript: promise.cardID == nil ? nil : { promises.goToQuote(promise) },
                                         onRestore: promises.restoreAction(quote.state))
                }.padding(.top, promises.closure(promise) == nil ? DSPromisesMetrics.sectionTop : DSSpace.s300)
                    .dsShellMeasurement("promise-quote")
            }
            activity.padding(.top, DSPromisesMetrics.activityTop)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: promise.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: titleDraft) { _, _ in if edit.refused == .title { edit.refused = nil; promises.clearError() } }
        .onChange(of: descriptionDraft) { _, _ in if edit.refused == .description { edit.refused = nil; promises.clearError() } }
    }
    @ViewBuilder private var title: some View {
        if edit.field == .title {
            let ownerID = promise.id, token = edit.token
            DSInPlaceTextEditor(text: $titleDraft, style: DSType.docTitle, color: .textPrimary, placeholder: "Promise title",
                                  limit: PromiseLimit.text, accessibilityName: "Promise title",
                                  tryCommit: { text, kind in commit(.title, ownerID: ownerID, token: token, text: text, kind: kind) },
                                  cancel: { cancel(.title, ownerID: ownerID, token: token) })
                .dsShellMeasurement("promise-title")
        } else {
            // No text selection here: it took the click, so the title never opened for editing.
            Text(promise.title).dsDocumentText(DSType.docTitle).foregroundStyle(DSColor.textPrimary.color)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .dsEditTrigger("Rename") { begin(.title, promise.title) }
                .dsShellMeasurement("promise-title")
        }
    }
    @ViewBuilder private var description: some View {
        if edit.field == .description {
            let ownerID = promise.id, token = edit.token
            DSInPlaceTextEditor(text: $descriptionDraft, style: DSType.docBody, color: .textBody, placeholder: "Add a description…", multiline: true,
                                  limit: PromiseLimit.description, accessibilityName: "Promise description",
                                  tryCommit: { text, kind in commit(.description, ownerID: ownerID, token: token, text: text, kind: kind) },
                                  cancel: { cancel(.description, ownerID: ownerID, token: token) })
                .dsShellMeasurement("promise-description")
        } else {
            Text(promise.description ?? "Add a description…").dsDocumentText(DSType.docBody)
                .foregroundStyle((promise.description == nil ? DSColor.textTertiary : .textBody).color)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .dsEditTrigger("Edit description") { begin(.description, promise.description ?? "") }
                .dsShellMeasurement("promise-description")
        }
    }
    @ViewBuilder private func closureCard(_ closure: PromiseCloseCard) -> some View {
        let header = DSPromiseClosureHeader(closure: closure) { promises.reopen(promise.id) }
        if let proof = closure.proof {
            DSPromiseQuoteCard(quote: proof, ownerName: promises.ownerName, meetingDate: proof.meeting.map(promises.meetingDate),
                                 link: closure.url, onRestore: promises.restoreAction(proof.state)) { header }
                .dsShellMeasurement("promise-closure")
        } else {
            VStack(alignment: .leading, spacing: DSSpace.s100) {
                header
                if let reason = closure.reason {
                    Text(reason).dsText(.footnote).foregroundStyle(DSColor.textBody.color).fixedSize(horizontal: false, vertical: true)
                }
                if let url = closure.url { DSPromiseClosureLink(url: url) }
            }.padding(DSSpace.s150).frame(maxWidth: .infinity, alignment: .leading)
                .background(DSColor.bgSurface.color, in: RoundedRectangle(cornerRadius: DSRadius.panel))
                .overlay(RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.borderSubtle.color, lineWidth: DSBorder.hairline))
                .dsShellMeasurement("promise-closure")
        }
    }
    /// History and comments.
    private var activity: some View { PromiseActivitySection(promises: promises, promise: promise) }
    /// Opening the other field saves the one being edited first (a click saves it earlier, on mouse down).
    private func begin(_ field: Field, _ value: String) {
        if let current = edit.field, current != field {
            let currentText = current == .title ? titleDraft : descriptionDraft
            guard commit(current, ownerID: edit.ownerID ?? promise.id, token: edit.token, text: currentText, kind: .blur) else { return }
        }
        promises.clearError()
        if field == .title { titleDraft = value } else { descriptionDraft = value }
        edit.begin(field, ownerID: promise.id, base: value)
    }
    private func cancel(_ field: Field, ownerID: UUID, token: UUID) {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return }
        edit.clear(); promises.clearError()
    }
    private func flushOnLeave(ownerID: UUID) {
        if let field = edit.field, edit.ownerID == ownerID, edit.refused != field {
            _ = save(field, ownerID: ownerID, text: field == .title ? titleDraft : descriptionDraft)
        }
        edit.clear()
    }
    @discardableResult private func save(_ field: Field, ownerID: UUID, text: String) -> Bool {
        switch field {
        case .title:
            // An emptied title goes back to the old one, as in Linear.
            let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title != edit.base else { return true }
            promises.setTitle(title, for: ownerID)
            return promises.editError == nil
        case .description:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != edit.base else { return true }
            promises.setDescription(trimmed, for: ownerID)
            return promises.editError == nil
        }
    }
    @discardableResult private func commit(_ field: Field, ownerID: UUID, token: UUID, text: String, kind: DSInPlaceTextEditor.CommitKind) -> Bool {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return true }
        if kind == .blur, edit.refused == field { edit.clear(); return true }
        guard save(field, ownerID: ownerID, text: text) else { edit.refused = field; return false }
        edit.clear(); return true
    }
}

/// Right column: Properties (Status, From, To, Due, Meeting) and the Linear card with «+».
struct PromiseSidebar: View {
    @Bindable var promises: PromisesModel
    let promise: Promise
    var width = DSNoteSidebarMetrics.width - DSNoteSidebarMetrics.trailing
    @State private var statusOpen = false
    @State private var selfOpen = false
    @State private var personOpen = false
    @State private var dueOpen = false
    @State private var meetingOpen = false
    @State private var linkEditor: NoteLinkEditor?
    @Environment(\.dsLinkDrafts) private var linkDrafts
    var body: some View {
        VStack(alignment: .leading, spacing: DSNoteSidebarMetrics.cardGap) {
            DSSidebarCard {
                DSSidebarCardHeader(title: "Properties")
                status
                if promise.direction == .owe { selfRow(label: "From"); personRow(label: "To") }
                else { personRow(label: "From"); selfRow(label: "To") }
                due
                meeting
            }.dsShellMeasurement("promise-properties")
            DSSidebarCard {
                HStack(spacing: DSSpace.s075) {
                    Text("Linear").dsText(.footnoteStrong).foregroundStyle(DSColor.textSecondary.color)
                    Spacer(minLength: 0)
                    DSIconButton(label: "Add Linear link", slot: DSSize.iconLg, active: linkEditor != nil, action: toggleLinkEditor) {
                        DSLucideIcon(name: "plus")
                    }
                        .dsPopover(isPresented: Binding(get: { linkEditor != nil }, set: { if !$0 { linkEditor = nil } }),
                                     alignment: .trailing, constrainToWindow: true, onCancel: cancelLink) {
                            if let editor = linkEditor {
                                DSLinkEditor(editor: editor, cancel: cancelLink, save: { saveLink(editor) })
                            }
                        }
                }.padding(.horizontal, DSSpace.s150).frame(height: DSNoteSidebarMetrics.row)
                ForEach(promises.links(promise)) { link in
                    DSPromiseLinkRow(link: link) { promises.removeLink(link) }
                }
            }.dsShellMeasurement("promise-links")
        }
        .frame(width: width, alignment: .topLeading)
        .onChange(of: promise.id) { _, _ in linkEditor = nil }
    }
    private var status: some View {
        DSProperty(label: "Status", spokenValue: promise.status.title + (promises.closedBy(promise).map { ", by " + $0 } ?? ""), open: $statusOpen) {
            DSPromiseStatusGlyph(status: promise.status)
            Text(promise.status.title).dsText(.footnote).foregroundStyle(DSColor.textBody.color)
            if let agent = promises.closedBy(promise) {
                Text("by " + agent).dsText(.caption).foregroundStyle(DSColor.textTertiary.color)
            }
        } picker: {
            DSPromiseStatusMenu(current: promise.status, statuses: promises.statuses) { status in statusOpen = false; promises.setStatus(status, for: promise.id) }
        }
    }
    private func selfRow(label: String) -> some View {
        let owner = promises.ownerSelfLabel
        return DSProperty(label: label, spokenValue: [owner.name, owner.tag].compactMap { $0 }.joined(separator: ", "), open: $selfOpen) {
            DSPromiseSelfAvatar(initials: promises.ownerInitials)
            Text(owner.name).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
            if let tag = owner.tag { Text(tag).dsText(.caption).foregroundStyle(DSColor.textTertiary.color) }
        } picker: {
            PromiseDirectionPicker(current: promise.direction) { direction in
                selfOpen = false; promises.setDirection(direction, for: promise.id)
            }
        }
    }
    private func personRow(label: String) -> some View {
        let counterpart = promises.counterpart(promise)
        return DSProperty(label: label, spokenValue: counterpart.displayName, open: $personOpen) {
            DSPromiseCounterpartAvatar(counterpart: counterpart)
            Text(counterpart.displayName).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
        } picker: {
            DSPromisePersonPicker(current: counterpart, people: promises.peopleMatching,
                choosePerson: { person in personOpen = false; promises.setPerson(person, for: promise.id) },
                chooseName: { name in personOpen = false; promises.setPersonName(name, for: promise.id) })
        }
    }
    private var due: some View {
        DSProperty(label: "Due", spokenValue: promises.dueLong(promise).map { long in promise.dueText.map { long + ", «" + $0 + "»" } ?? long } ?? "Not set", open: $dueOpen) {
            DSPromiseDueGlyph(color: promises.urgency(promise) == .overdue ? .statusError
                : promises.urgency(promise) == .soon ? .statusWarning : .textSecondary)
            if let long = promises.dueLong(promise) {
                Text(long).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
                if let said = promise.dueText {
                    Text("«" + said + "»").dsText(.caption).foregroundStyle(DSColor.textTertiary.color).lineLimit(1)
                }
            } else {
                Text("Set due date").dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
            }
        } picker: {
            PromiseDuePicker(promises: promises, current: promise.dueDate.flatMap(promises.day)) { date in
                dueOpen = false; promises.setDue(date, for: promise.id)
            }
        }
    }
    private var meeting: some View {
        let current = promises.meeting(promise)
        return DSProperty(label: "Meeting", spokenValue: current?.title ?? "No meeting", open: $meetingOpen) {
            if let current {
                DSBreadcrumbTile(title: current.title, icon: current.icon, tileColor: current.tileColor)
                Text(current.title).dsText(.footnote).foregroundStyle(DSColor.textBody.color).lineLimit(1)
            } else {
                DSIconView(icon: .objectCalendar, size: DSSize.iconSm).foregroundStyle(DSColor.textTertiary.color)
                Text("No meeting").dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
            }
        } picker: {
            DSPromiseMeetingPicker(current: promise.cardID, meetings: promises.recentMeetings, date: promises.meetingDate) { id in
                meetingOpen = false; promises.setMeeting(id, for: promise.id)
            }
        }
    }
    private func toggleLinkEditor() {
        if linkEditor != nil { linkEditor = nil }
        else { linkEditor = linkDrafts?.editor(for: .promise(promise.id)) ?? NoteLinkEditor() }
    }
    private func cancelLink() {
        linkDrafts?.discard(for: .promise(promise.id))
        linkEditor = nil
    }
    private func saveLink(_ editor: NoteLinkEditor) {
        let promiseID = promise.id
        Task {
            let saved = await editor.submit { _, url, title in try promises.addLink(url: url, title: title, to: promiseID) }
            if saved {
                linkDrafts?.discard(for: .promise(promiseID))
                if linkEditor === editor { linkEditor = nil }
            }
        }
    }
}

/// New promise window: «You → Name» chip, Status, Due, Meeting, Linear, Create more.
struct NewPromiseSheet: View {
    @Bindable var promises: PromisesModel
    /// The draft a leaving sheet keeps showing after Cancel or Create.
    var last: PromiseDraft?
    @State private var statusOpen = false
    @State private var personOpen = false
    @State private var dueOpen = false
    @State private var meetingOpen = false
    @State private var linkEditor: NoteLinkEditor?
    @FocusState private var focus: Field?
    @Environment(\.dsNativeControls) private var nativeControls
    private enum Field { case title, description }
    var body: some View {
        DSCreateModal(width: DSPromisesMetrics.composerWidth, label: "New promise", primaryTitle: "Create promise",
                        canSubmit: draft.missing == nil, submitHelp: draft.missing ?? "",
                        dismiss: promises.cancelNew, submit: { promises.createDraft() }) {
            DSPromiseDirectionSwitch(direction: binding(\.direction))
        } fields: {
            field(binding(\.title), placeholder: "Promise title", style: DSPromisesMetrics.composerTitle, focus: .title)
            DSLimitCaption(count: draft.title.count, limit: PromiseLimit.text)
            VStack(alignment: .leading, spacing: DSSpace.s100) {
                field(binding(\.description), placeholder: "Add a description…", style: DSType.docBody, focus: .description, multiline: true)
                DSLimitCaption(count: draft.description.count, limit: PromiseLimit.description)
            }.padding(.bottom, DSSpace.s300)
            chips
            DSInlineError(message: promises.editError, style: .caption)
        } options: {
            footerOptions
        }
        .dsShellMeasurement("new-promise")
    }
    private var draft: PromiseDraft { promises.draft ?? last ?? PromiseDraft(direction: .owe) }
    private func binding<Value>(_ path: WritableKeyPath<PromiseDraft, Value>) -> Binding<Value> {
        // Through the model: a stale error goes as soon as something changes.
        Binding(get: { draft[keyPath: path] }, set: { value in promises.editDraft { $0[keyPath: path] = value } })
    }
    @ViewBuilder private func field(_ text: Binding<String>, placeholder: String, style: DSDocumentType, focus field: Field, multiline: Bool = false) -> some View {
        if nativeControls {
            TextField("", text: text, prompt: Text(placeholder).foregroundStyle(DSColor.textTertiary.color), axis: multiline ? .vertical : .horizontal)
                .textFieldStyle(.plain).dsDocumentText(style)
                .foregroundStyle((field == .title ? DSColor.textPrimary : .textBody).color)
                .focused($focus, equals: field).accessibilityLabel(placeholder)
                .onSubmit { if field == .title { focus = .description } }
        } else {
            Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue).dsDocumentText(style)
                .foregroundStyle((text.wrappedValue.isEmpty ? DSColor.textTertiary : field == .title ? .textPrimary : .textBody).color)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var chips: some View {
        let current = draft
        let counterpart = PromiseCounterpart(person: current.personID.flatMap { promises.people?.store.person(id: $0) }, name: current.personName)
        return DSPromiseFlow(spacing: DSSpace.s075) {
            DSPromiseComposerChip(title: current.status.title, open: statusOpen, action: { statusOpen.toggle() }) {
                DSPromiseStatusGlyph(status: current.status)
            }.dsPopover(isPresented: $statusOpen, constrainToWindow: true) {
                DSPromiseStatusMenu(current: current.status, statuses: promises.statuses) { status in statusOpen = false; promises.draft?.status = status }
            }
            DSPromiseComposerChip(title: personTitle(current, counterpart), placeholder: current.trimmedPerson.isEmpty, open: personOpen,
                                    action: { personOpen.toggle() }) {
                if current.trimmedPerson.isEmpty {
                    DSLucideIcon(name: "user", size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
                } else {
                    DSPromiseCounterpartAvatar(counterpart: counterpart, size: DSSize.iconMd)
                }
            }.dsPopover(isPresented: $personOpen, constrainToWindow: true) {
                DSPromisePersonPicker(current: counterpart, people: promises.peopleMatching,
                    choosePerson: { person in personOpen = false; promises.draft?.personID = person.id; promises.draft?.personName = person.displayName },
                    chooseName: { name in personOpen = false; promises.draft?.personID = nil; promises.draft?.personName = name })
            }
            DSPromiseComposerChip(title: promises.day(current.dueDate).map { promises.format($0, "EEE, MMM d") } ?? "Due date",
                                    placeholder: current.dueDate.isEmpty, open: dueOpen, action: { dueOpen.toggle() }) {
                DSPromiseDueGlyph()
            }.dsPopover(isPresented: $dueOpen, constrainToWindow: true) {
                PromiseDuePicker(promises: promises, current: promises.day(current.dueDate)) { date in
                    dueOpen = false; promises.draft?.dueDate = date.map(promises.dayString) ?? ""
                }
            }
            let meeting = current.cardID.flatMap(promises.meeting(cardID:))
            DSPromiseComposerChip(title: meeting?.title ?? "Meeting", placeholder: meeting == nil, open: meetingOpen, action: { meetingOpen.toggle() }) {
                if let meeting { DSBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor) }
                else { DSIconView(icon: .objectCalendar, size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color) }
            }.dsPopover(isPresented: $meetingOpen, constrainToWindow: true) {
                DSPromiseMeetingPicker(current: current.cardID, meetings: promises.recentMeetings, date: promises.meetingDate) { id in
                    meetingOpen = false; promises.draft?.cardID = id
                }
            }
            let linkTitle = current.url.map { url in PromiseLink(promiseID: UUID(), url: url, title: current.urlTitle) }
            DSPromiseComposerChip(title: linkTitle.map { $0.linearIdentifier ?? $0.shownTitle ?? "Linear" } ?? "Linear",
                                    placeholder: linkTitle == nil, open: linkEditor != nil, action: toggleLinkEditor) {
                Image("brand-linear", bundle: DSIcon.bundle).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: DSSize.iconSm, height: DSSize.iconSm)
                    .foregroundStyle((linkTitle == nil ? DSColor.textSecondary : .accentDefault).color)
            }.dsPopover(isPresented: Binding(get: { linkEditor != nil }, set: { if !$0 { linkEditor = nil } }),
                          constrainToWindow: true, onCancel: cancelLink) {
                if let editor = linkEditor {
                    DSLinkEditor(editor: editor, cancel: cancelLink, save: { saveLink(editor) })
                }
            }
        }
    }
    private func toggleLinkEditor() {
        if linkEditor != nil { linkEditor = nil; return }
        let editor = NoteLinkEditor(url: draft.linkDraftURL, title: draft.linkDraftTitle)
        editor.onChange = { [weak promises, weak editor] in
            guard let promises, let editor, promises.draft != nil else { return }
            let blank = editor.isBlank
            let nextURL = blank ? "" : editor.url
            let nextTitle = blank ? "" : editor.title
            if promises.draft?.linkDraftURL != nextURL || promises.draft?.linkDraftTitle != nextTitle {
                promises.draft?.linkDraftURL = nextURL
                promises.draft?.linkDraftTitle = nextTitle
            }
        }
        linkEditor = editor
    }
    private func cancelLink() {
        linkEditor?.onChange = nil
        linkEditor = nil
        promises.draft?.linkDraftURL = ""
        promises.draft?.linkDraftTitle = ""
    }
    private func saveLink(_ editor: NoteLinkEditor) {
        Task {
            let saved = await editor.submit { _, url, title in
                let normalized = try NormalizedNoteLink.normalize(url, title: title)
                promises.draft?.url = normalized.url
                promises.draft?.urlTitle = title
            }
            if saved {
                editor.onChange = nil
                promises.draft?.linkDraftURL = ""
                promises.draft?.linkDraftTitle = ""
                if linkEditor === editor { linkEditor = nil }
            }
        }
    }
    /// "You → Alex Doe" for I owe, "Alex Doe → You" for Owed to me.
    private func personTitle(_ draft: PromiseDraft, _ counterpart: PromiseCounterpart) -> String {
        let name = draft.trimmedPerson.isEmpty ? "Person" : counterpart.displayName
        return draft.direction == .owe ? "You → " + name : name + " → You"
    }
    private var footerOptions: some View {
        HStack(spacing: DSSpace.s150) {
            // A promise is always with someone: once there is a title, say what is missing.
            if !draft.trimmedTitle.isEmpty, draft.trimmedPerson.isEmpty {
                Text("Choose who the promise is with").dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                    .dsShellMeasurement("new-promise-person-hint")
            }
            Spacer(minLength: 0)
            HStack(spacing: DSSpace.s100) {
                DSToggle(label: "Create more", isOn: $promises.createMore, size: .small)
                Text("Create more").dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
            }
        }
    }
}

struct PromiseDirectionPicker: View {
    let current: PromiseDirection
    var choose: (PromiseDirection) -> Void
    @StateObject private var picker = DSPickerController()
    var body: some View {
        let entries = PromiseDirection.allCases.map { direction in DSPickerEntry(direction) { choose(direction) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: current, filter: "")
        DSPickerSurface(label: "Direction") {
            ForEach(PromiseDirection.allCases) { direction in
                DSPickerRow(title: direction.title, selected: direction == current,
                              highlighted: active == AnyHashable(direction),
                              onHighlight: { picker.hover(direction) }) {
                    DSLucideIcon(name: direction == .owe ? "user" : "users", size: DSSize.iconSm).foregroundStyle(DSColor.textSecondary.color)
                } action: { choose(direction) }
            }
        }.dsPicker(picker, entries: entries, initial: current)
    }
}

/// Due date picker bound to the model's display time zone while preserving the system calendar's week layout.
struct PromiseDuePicker: View {
    let promises: PromisesModel
    var current: Date?
    var choose: (Date?) -> Void
    @Environment(\.calendar) private var environmentCalendar
    var body: some View {
        var calendar = environmentCalendar
        calendar.timeZone = promises.timeZone
        return DSPromiseDuePicker(current: current, presets: promises.duePresets(),
                                    detail: { promises.format($0, "EEE, MMM d") }, choose: choose)
            .environment(\.timeZone, promises.timeZone)
            .environment(\.calendar, calendar)
    }
}

// MARK: - Meeting

private struct PromisesKey: EnvironmentKey { static let defaultValue: PromisesModel? = nil }
extension EnvironmentValues {
    /// The window's Promises model, for the meeting page's Promises tab and transcript lines.
    var appPromises: PromisesModel? {
        get { self[PromisesKey.self] }
        set { self[PromisesKey.self] = newValue }
    }
}

/// Re-renders its content on every Promises change (an agent write included).
struct PromisesReader<Content: View>: View {
    @Bindable var promises: PromisesModel
    @ViewBuilder var content: (PromisesModel) -> Content
    var body: some View { content(promises) }
}

/// The meeting's Promises tab beside Summary/Notes/Transcript. Two groups with «+»
/// (New promise with this meeting); a row opens the promise as a window over the meeting.
struct MeetingPromisesTab: View {
    @Bindable var promises: PromisesModel
    let cardID: UUID
    var body: some View {
        let groups = promises.meetingGroups(cardID: cardID)
        if groups.isEmpty {
            DSEmptyPlacement {
                // The Promises section's own empty state: glyph above the title.
                DSPromisesEmptyState(detail: "Promises made at this meeting will appear here.",
                                       measurement: "meeting-promises-empty") { promises.startNew(cardID: cardID) }
                    .frame(maxWidth: .infinity)
            }.padding(.top, DSLayout.transcriptEmptyTop - DSLayout.emptyTop - DSSpace.s250)
        } else {
            VStack(alignment: .leading, spacing: DSSpace.s050) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: .zero) {
                        DSPromiseGroupHeader(direction: group.direction, count: group.promises.count, showsChevron: false,
                                               add: { promises.startNew(direction: group.direction, cardID: cardID) })
                        ForEach(group.promises) { promise in
                            DSPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
                                           counterpart: promises.counterpart(promise), showsMeeting: false, compact: true,
                                           statuses: promises.statuses, open: { promises.present(promise.id) }, setStatus: { promises.setStatus($0, for: promise.id) })
                        }
                    }
                }
            }.dsShellMeasurement("meeting-promises")
        }
    }
}
