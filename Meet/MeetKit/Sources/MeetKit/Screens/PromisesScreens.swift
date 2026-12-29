import AppKit
import SwiftUI

/// Promises list: View Bar, groups by direction, rows; empty state without tabs.
struct PromisesListScreen: View {
    @Bindable var promises: PromisesModel
    @State private var collapsed: Set<PromiseDirection> = []
    var body: some View {
        // A stopped observation says so instead of freezing on old rows.
        if let error = promises.loadError {
            MeetErrorBanner(title: "Cannot load promises", detail: error, retry: promises.retryLoad)
                .padding(.horizontal, MeetSpace.s200).padding(.top, MeetSpace.s150)
        }
        if !promises.isLoaded {
            // The first value is fetched off the main thread: nothing rather than an empty state.
            Color.clear
        } else if promises.isEmpty {
            MeetPromisesEmptyState { promises.startNew() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                // Lazy (PERF-01): only the visible rows exist. An eager stack of 1,500 rows
                // made every update walk all of them for accessibility focus (> 30 s hangs).
                LazyVStack(alignment: .leading, spacing: .zero) {
                    MeetPromisesViewBar(tab: $promises.tab, status: $promises.statusFilter)
                    let groups = promises.groups
                    if groups.isEmpty {
                        Text(promises.statusFilter == .closed ? "No closed promises" : "No open promises")
                            .meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                            .padding(.horizontal, MeetSpace.s150).padding(.top, MeetSpace.s200)
                    }
                    ForEach(groups) { group in
                        MeetPromiseGroupHeader(direction: group.direction, count: group.promises.count, collapsed: collapsed.contains(group.direction),
                            toggle: { toggle(group.direction) }, add: { promises.startNew(direction: group.direction) })
                        if !collapsed.contains(group.direction) {
                            ForEach(group.promises) { promise in row(promise).meetListRow() }
                        }
                        // The gap under each group (was the group stack's bottom padding).
                        Color.clear.frame(height: MeetSpace.s050)
                    }
                }
                // A promise whose status changed slides to its new group.
                .meetListChanges(promises.groups.flatMap { [$0.direction.rawValue] + $0.promises.map(\.id.uuidString) })
                .padding(.horizontal, MeetSpace.s100).padding(.bottom, MeetSpace.s200)
            }
            .accessibilityIdentifier("promises-list")
        }
    }
    private func row(_ promise: Promise) -> some View {
        MeetPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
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
        MeetNotePage(back: {}, scrollIdentity: promise.id, sidebar: AnyView(PromiseSidebar(promises: promises, promise: promise)),
                     topBar: AnyView(MeetPromiseTopBar(title: promise.title, collapsed: collapsed, fullScreen: fullScreen,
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
        MeetPromiseSheet(width: MeetPromisesMetrics.modalWidth, top: MeetPromisesMetrics.modalTop, fill: .bgMain, dismiss: promises.dismissModal) {
            VStack(spacing: .zero) {
                header
                ScrollView {
                    HStack(alignment: .top, spacing: .zero) {
                        // The modal keeps its own sidebar beside the column.
                        PromiseColumn(promises: promises, promise: promise).environment(\.meetNarrowPanel, nil)
                            .padding(.horizontal, MeetPromisesMetrics.modalGutter).padding(.top, MeetSpace.s300).padding(.bottom, MeetSpace.s400)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        PromiseSidebar(promises: promises, promise: promise, width: MeetPromisesMetrics.modalSidebar - MeetSpace.s200)
                            .padding(.trailing, MeetSpace.s200).padding(.vertical, MeetSpace.s300)
                    }
                }.scrollIndicators(.never)
            }
        }
        .meetShellMeasurement("promise-modal")
    }
    private var header: some View {
        HStack(spacing: MeetSpace.s050) {
            if let meeting = promises.meeting(promise) {
                HStack(spacing: MeetSpace.s075) {
                    MeetBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor)
                    Text(meeting.title).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).lineLimit(1)
                }.padding(.horizontal, MeetSpace.s075)
                MeetIconView(icon: .chevronRight, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
            }
            Text("Promises").meetText(.footnoteStrong).foregroundStyle(MeetColor.textPrimary.color).padding(.horizontal, MeetSpace.s075)
            Spacer(minLength: 0)
            MeetPromisesPillButton(title: "Open page", icon: .arrowUpRight, height: MeetSize.controlSm, action: promises.openModalAsPage)
            MeetButton(variant: .ghost, size: .sm, icon: .actionMore, active: moreOpen) { moreOpen.toggle() }
                .accessibilityLabel("More")
                .meetGlassMenu(isPresented: $moreOpen, width: MeetGlassMenuMetrics.noteWidth, items: PromiseMenu.items(promises, promise))
            MeetPromiseIconButton(icon: .actionClose, size: MeetSize.controlSm, label: "Close", action: promises.dismissModal)
                .meetModalShortcut(.cancelAction)
        }.padding(.leading, MeetSpace.s150).padding(.trailing, MeetSpace.s125)
            .frame(height: MeetPromisesMetrics.modalHeader)
            .overlay(alignment: .bottom) { MeetColor.borderPanel.color.frame(height: MeetBorder.hairline) }
    }
}

enum PromiseMenu {
    @MainActor static func items(_ promises: PromisesModel, _ promise: Promise) -> [MeetGlassMenuItem] {
        var items = [MeetGlassMenuItem(id: "promise-copy", title: "Copy title", icon: .copy) {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(promise.title, forType: .string)
        }]
        if promise.status.isClosed {
            items.append(MeetGlassMenuItem(id: "promise-reopen", title: "Reopen", icon: .refreshCw) { promises.reopen(promise.id) })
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
            description.padding(.top, MeetSpace.s100)
            // The page's own edits; the New promise sheet over it shows its error itself.
            MeetInlineError(message: promises.draft == nil ? promises.editError : nil).padding(.top, MeetSpace.s100)
            MeetNarrowPanelSlot()
            if let closure = promises.closure(promise) {
                closureCard(closure).padding(.top, MeetSpace.s300)
            }
            if let quote = promises.quote(promise) {
                VStack(alignment: .leading, spacing: MeetSpace.s100) {
                    Text("Said at the meeting").meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                    MeetPromiseQuoteCard(quote: quote, ownerName: promises.ownerName, meetingDate: quote.meeting.map(promises.meetingDate),
                                         showInTranscript: promise.cardID == nil ? nil : { promises.goToQuote(promise) },
                                         onRestore: promises.restoreAction(quote.state))
                }.padding(.top, promises.closure(promise) == nil ? MeetPromisesMetrics.sectionTop : MeetSpace.s300)
                    .meetShellMeasurement("promise-quote")
            }
            activity.padding(.top, MeetPromisesMetrics.activityTop)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: promise.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: titleDraft) { _, _ in if edit.refused == .title { edit.refused = nil; promises.clearError() } }
        .onChange(of: descriptionDraft) { _, _ in if edit.refused == .description { edit.refused = nil; promises.clearError() } }
    }
    @ViewBuilder private var title: some View {
        if edit.field == .title {
            let ownerID = promise.id, token = edit.token
            MeetInPlaceTextEditor(text: $titleDraft, style: MeetType.docTitle, color: .textPrimary, placeholder: "Promise title",
                                  limit: PromiseLimit.text, accessibilityName: "Promise title",
                                  tryCommit: { text, kind in commit(.title, ownerID: ownerID, token: token, text: text, kind: kind) },
                                  cancel: { cancel(.title, ownerID: ownerID, token: token) })
                .meetShellMeasurement("promise-title")
        } else {
            // No text selection here: it took the click, so the title never opened for editing.
            Text(promise.title).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .meetEditTrigger("Rename") { begin(.title, promise.title) }
                .meetShellMeasurement("promise-title")
        }
    }
    @ViewBuilder private var description: some View {
        if edit.field == .description {
            let ownerID = promise.id, token = edit.token
            MeetInPlaceTextEditor(text: $descriptionDraft, style: MeetType.docBody, color: .textBody, placeholder: "Add a description…", multiline: true,
                                  limit: PromiseLimit.description, accessibilityName: "Promise description",
                                  tryCommit: { text, kind in commit(.description, ownerID: ownerID, token: token, text: text, kind: kind) },
                                  cancel: { cancel(.description, ownerID: ownerID, token: token) })
                .meetShellMeasurement("promise-description")
        } else {
            Text(promise.description ?? "Add a description…").meetDocumentText(MeetType.docBody)
                .foregroundStyle((promise.description == nil ? MeetColor.textTertiary : .textBody).color)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                .meetEditTrigger("Edit description") { begin(.description, promise.description ?? "") }
                .meetShellMeasurement("promise-description")
        }
    }
    @ViewBuilder private func closureCard(_ closure: PromiseCloseCard) -> some View {
        let header = MeetPromiseClosureHeader(closure: closure) { promises.reopen(promise.id) }
        if let proof = closure.proof {
            MeetPromiseQuoteCard(quote: proof, ownerName: promises.ownerName, meetingDate: proof.meeting.map(promises.meetingDate),
                                 link: closure.url, onRestore: promises.restoreAction(proof.state)) { header }
                .meetShellMeasurement("promise-closure")
        } else {
            VStack(alignment: .leading, spacing: MeetSpace.s100) {
                header
                if let reason = closure.reason {
                    Text(reason).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).fixedSize(horizontal: false, vertical: true)
                }
                if let url = closure.url { MeetPromiseClosureLink(url: url) }
            }.padding(MeetSpace.s150).frame(maxWidth: .infinity, alignment: .leading)
                .background(MeetColor.bgSurface.color, in: RoundedRectangle(cornerRadius: MeetRadius.panel))
                .overlay(RoundedRectangle(cornerRadius: MeetRadius.panel).strokeBorder(MeetColor.borderSubtle.color, lineWidth: MeetBorder.hairline))
                .meetShellMeasurement("promise-closure")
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
    @discardableResult private func commit(_ field: Field, ownerID: UUID, token: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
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
    var width = MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing
    @State private var statusOpen = false
    @State private var selfOpen = false
    @State private var personOpen = false
    @State private var dueOpen = false
    @State private var meetingOpen = false
    @State private var linkEditor: NoteLinkEditor?
    @Environment(\.meetLinkDrafts) private var linkDrafts
    var body: some View {
        VStack(alignment: .leading, spacing: MeetNoteSidebarMetrics.cardGap) {
            MeetSidebarCard {
                MeetSidebarCardHeader(title: "Properties")
                status
                if promise.direction == .owe { selfRow(label: "From"); personRow(label: "To") }
                else { personRow(label: "From"); selfRow(label: "To") }
                due
                meeting
            }.meetShellMeasurement("promise-properties")
            MeetSidebarCard {
                HStack(spacing: MeetSpace.s075) {
                    Text("Linear").meetText(.footnoteStrong).foregroundStyle(MeetColor.textSecondary.color)
                    Spacer(minLength: 0)
                    MeetIconButton(label: "Add Linear link", slot: MeetSize.iconLg, active: linkEditor != nil, action: toggleLinkEditor) {
                        MeetLucideIcon(name: "plus")
                    }
                        .meetPopover(isPresented: Binding(get: { linkEditor != nil }, set: { if !$0 { linkEditor = nil } }),
                                     alignment: .trailing, constrainToWindow: true, onCancel: cancelLink) {
                            if let editor = linkEditor {
                                MeetLinkEditor(editor: editor, cancel: cancelLink, save: { saveLink(editor) })
                            }
                        }
                }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
                ForEach(promises.links(promise)) { link in
                    MeetPromiseLinkRow(link: link) { promises.removeLink(link) }
                }
            }.meetShellMeasurement("promise-links")
        }
        .frame(width: width, alignment: .topLeading)
        .onChange(of: promise.id) { _, _ in linkEditor = nil }
    }
    private var status: some View {
        MeetProperty(label: "Status", spokenValue: promise.status.title + (promises.closedBy(promise).map { ", by " + $0 } ?? ""), open: $statusOpen) {
            MeetPromiseStatusGlyph(status: promise.status)
            Text(promise.status.title).meetText(.footnote).foregroundStyle(MeetColor.textBody.color)
            if let agent = promises.closedBy(promise) {
                Text("by " + agent).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color)
            }
        } picker: {
            MeetPromiseStatusMenu(current: promise.status, statuses: promises.statuses) { status in statusOpen = false; promises.setStatus(status, for: promise.id) }
        }
    }
    private func selfRow(label: String) -> some View {
        let owner = promises.ownerSelfLabel
        return MeetProperty(label: label, spokenValue: [owner.name, owner.tag].compactMap { $0 }.joined(separator: ", "), open: $selfOpen) {
            MeetPromiseSelfAvatar(initials: promises.ownerInitials)
            Text(owner.name).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
            if let tag = owner.tag { Text(tag).meetText(.caption).foregroundStyle(MeetColor.textTertiary.color) }
        } picker: {
            PromiseDirectionPicker(current: promise.direction) { direction in
                selfOpen = false; promises.setDirection(direction, for: promise.id)
            }
        }
    }
    private func personRow(label: String) -> some View {
        let counterpart = promises.counterpart(promise)
        return MeetProperty(label: label, spokenValue: counterpart.displayName, open: $personOpen) {
            MeetPromiseCounterpartAvatar(counterpart: counterpart)
            Text(counterpart.displayName).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
        } picker: {
            MeetPromisePersonPicker(current: counterpart, people: promises.peopleMatching,
                choosePerson: { person in personOpen = false; promises.setPerson(person, for: promise.id) },
                chooseName: { name in personOpen = false; promises.setPersonName(name, for: promise.id) })
        }
    }
    private var due: some View {
        MeetProperty(label: "Due", spokenValue: promises.dueLong(promise).map { long in promise.dueText.map { long + ", «" + $0 + "»" } ?? long } ?? "Not set", open: $dueOpen) {
            MeetPromiseDueGlyph(color: promises.urgency(promise) == .overdue ? .statusError
                : promises.urgency(promise) == .soon ? .statusWarning : .textSecondary)
            if let long = promises.dueLong(promise) {
                Text(long).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                if let said = promise.dueText {
                    Text("«" + said + "»").meetText(.caption).foregroundStyle(MeetColor.textTertiary.color).lineLimit(1)
                }
            } else {
                Text("Set due date").meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
            }
        } picker: {
            PromiseDuePicker(promises: promises, current: promise.dueDate.flatMap(promises.day)) { date in
                dueOpen = false; promises.setDue(date, for: promise.id)
            }
        }
    }
    private var meeting: some View {
        let current = promises.meeting(promise)
        return MeetProperty(label: "Meeting", spokenValue: current?.title ?? "No meeting", open: $meetingOpen) {
            if let current {
                MeetBreadcrumbTile(title: current.title, icon: current.icon, tileColor: current.tileColor)
                Text(current.title).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
            } else {
                MeetIconView(icon: .objectCalendar, size: MeetSize.iconSm).foregroundStyle(MeetColor.textTertiary.color)
                Text("No meeting").meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
            }
        } picker: {
            MeetPromiseMeetingPicker(current: promise.cardID, meetings: promises.recentMeetings, date: promises.meetingDate) { id in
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
    @Environment(\.meetNativeControls) private var nativeControls
    private enum Field { case title, description }
    var body: some View {
        MeetCreateModal(width: MeetPromisesMetrics.composerWidth, label: "New promise", primaryTitle: "Create promise",
                        canSubmit: draft.missing == nil, submitHelp: draft.missing ?? "",
                        dismiss: promises.cancelNew, submit: { promises.createDraft() }) {
            MeetPromiseDirectionSwitch(direction: binding(\.direction))
        } fields: {
            field(binding(\.title), placeholder: "Promise title", style: MeetPromisesMetrics.composerTitle, focus: .title)
            MeetLimitCaption(count: draft.title.count, limit: PromiseLimit.text)
            VStack(alignment: .leading, spacing: MeetSpace.s100) {
                field(binding(\.description), placeholder: "Add a description…", style: MeetType.docBody, focus: .description, multiline: true)
                MeetLimitCaption(count: draft.description.count, limit: PromiseLimit.description)
            }.padding(.bottom, MeetSpace.s300)
            chips
            MeetInlineError(message: promises.editError, style: .caption)
        } options: {
            footerOptions
        }
        .meetShellMeasurement("new-promise")
    }
    private var draft: PromiseDraft { promises.draft ?? last ?? PromiseDraft(direction: .owe) }
    private func binding<Value>(_ path: WritableKeyPath<PromiseDraft, Value>) -> Binding<Value> {
        // Through the model: a stale error goes as soon as something changes.
        Binding(get: { draft[keyPath: path] }, set: { value in promises.editDraft { $0[keyPath: path] = value } })
    }
    @ViewBuilder private func field(_ text: Binding<String>, placeholder: String, style: MeetDocumentType, focus field: Field, multiline: Bool = false) -> some View {
        if nativeControls {
            TextField("", text: text, prompt: Text(placeholder).foregroundStyle(MeetColor.textTertiary.color), axis: multiline ? .vertical : .horizontal)
                .textFieldStyle(.plain).meetDocumentText(style)
                .foregroundStyle((field == .title ? MeetColor.textPrimary : .textBody).color)
                .focused($focus, equals: field).accessibilityLabel(placeholder)
                .onSubmit { if field == .title { focus = .description } }
        } else {
            Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue).meetDocumentText(style)
                .foregroundStyle((text.wrappedValue.isEmpty ? MeetColor.textTertiary : field == .title ? .textPrimary : .textBody).color)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var chips: some View {
        let current = draft
        let counterpart = PromiseCounterpart(person: current.personID.flatMap { promises.people?.store.person(id: $0) }, name: current.personName)
        return MeetPromiseFlow(spacing: MeetSpace.s075) {
            MeetPromiseComposerChip(title: current.status.title, open: statusOpen, action: { statusOpen.toggle() }) {
                MeetPromiseStatusGlyph(status: current.status)
            }.meetPopover(isPresented: $statusOpen, constrainToWindow: true) {
                MeetPromiseStatusMenu(current: current.status, statuses: promises.statuses) { status in statusOpen = false; promises.draft?.status = status }
            }
            MeetPromiseComposerChip(title: personTitle(current, counterpart), placeholder: current.trimmedPerson.isEmpty, open: personOpen,
                                    action: { personOpen.toggle() }) {
                if current.trimmedPerson.isEmpty {
                    MeetLucideIcon(name: "user", size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
                } else {
                    MeetPromiseCounterpartAvatar(counterpart: counterpart, size: MeetSize.iconMd)
                }
            }.meetPopover(isPresented: $personOpen, constrainToWindow: true) {
                MeetPromisePersonPicker(current: counterpart, people: promises.peopleMatching,
                    choosePerson: { person in personOpen = false; promises.draft?.personID = person.id; promises.draft?.personName = person.displayName },
                    chooseName: { name in personOpen = false; promises.draft?.personID = nil; promises.draft?.personName = name })
            }
            MeetPromiseComposerChip(title: promises.day(current.dueDate).map { promises.format($0, "EEE, MMM d") } ?? "Due date",
                                    placeholder: current.dueDate.isEmpty, open: dueOpen, action: { dueOpen.toggle() }) {
                MeetPromiseDueGlyph()
            }.meetPopover(isPresented: $dueOpen, constrainToWindow: true) {
                PromiseDuePicker(promises: promises, current: promises.day(current.dueDate)) { date in
                    dueOpen = false; promises.draft?.dueDate = date.map(promises.dayString) ?? ""
                }
            }
            let meeting = current.cardID.flatMap(promises.meeting(cardID:))
            MeetPromiseComposerChip(title: meeting?.title ?? "Meeting", placeholder: meeting == nil, open: meetingOpen, action: { meetingOpen.toggle() }) {
                if let meeting { MeetBreadcrumbTile(title: meeting.title, icon: meeting.icon, tileColor: meeting.tileColor) }
                else { MeetIconView(icon: .objectCalendar, size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color) }
            }.meetPopover(isPresented: $meetingOpen, constrainToWindow: true) {
                MeetPromiseMeetingPicker(current: current.cardID, meetings: promises.recentMeetings, date: promises.meetingDate) { id in
                    meetingOpen = false; promises.draft?.cardID = id
                }
            }
            let linkTitle = current.url.map { url in PromiseLink(promiseID: UUID(), url: url, title: current.urlTitle) }
            MeetPromiseComposerChip(title: linkTitle.map { $0.linearIdentifier ?? $0.shownTitle ?? "Linear" } ?? "Linear",
                                    placeholder: linkTitle == nil, open: linkEditor != nil, action: toggleLinkEditor) {
                Image("brand-linear", bundle: MeetIcon.bundle).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: MeetSize.iconSm, height: MeetSize.iconSm)
                    .foregroundStyle((linkTitle == nil ? MeetColor.textSecondary : .accentDefault).color)
            }.meetPopover(isPresented: Binding(get: { linkEditor != nil }, set: { if !$0 { linkEditor = nil } }),
                          constrainToWindow: true, onCancel: cancelLink) {
                if let editor = linkEditor {
                    MeetLinkEditor(editor: editor, cancel: cancelLink, save: { saveLink(editor) })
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
        HStack(spacing: MeetSpace.s150) {
            // A promise is always with someone: once there is a title, say what is missing.
            if !draft.trimmedTitle.isEmpty, draft.trimmedPerson.isEmpty {
                Text("Choose who the promise is with").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                    .meetShellMeasurement("new-promise-person-hint")
            }
            Spacer(minLength: 0)
            HStack(spacing: MeetSpace.s100) {
                MeetToggle(label: "Create more", isOn: $promises.createMore, size: .small)
                Text("Create more").meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
            }
        }
    }
}

struct PromiseDirectionPicker: View {
    let current: PromiseDirection
    var choose: (PromiseDirection) -> Void
    @StateObject private var picker = MeetPickerController()
    var body: some View {
        let entries = PromiseDirection.allCases.map { direction in MeetPickerEntry(direction) { choose(direction) } }
        let active = picker.activeHighlight(in: entries.map(\.id), initial: current, filter: "")
        MeetPickerSurface(label: "Direction") {
            ForEach(PromiseDirection.allCases) { direction in
                MeetPickerRow(title: direction.title, selected: direction == current,
                              highlighted: active == AnyHashable(direction),
                              onHighlight: { picker.hover(direction) }) {
                    MeetLucideIcon(name: direction == .owe ? "user" : "users", size: MeetSize.iconSm).foregroundStyle(MeetColor.textSecondary.color)
                } action: { choose(direction) }
            }
        }.meetPicker(picker, entries: entries, initial: current)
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
        return MeetPromiseDuePicker(current: current, presets: promises.duePresets(),
                                    detail: { promises.format($0, "EEE, MMM d") }, choose: choose)
            .environment(\.timeZone, promises.timeZone)
            .environment(\.calendar, calendar)
    }
}

// MARK: - Meeting

private struct MeetPromisesKey: EnvironmentKey { static let defaultValue: PromisesModel? = nil }
extension EnvironmentValues {
    /// The window's Promises model, for the meeting page's Promises tab and transcript lines.
    var meetPromises: PromisesModel? {
        get { self[MeetPromisesKey.self] }
        set { self[MeetPromisesKey.self] = newValue }
    }
}

/// Re-renders its content on every Promises change (an agent write included).
struct MeetPromisesReader<Content: View>: View {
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
            MeetEmptyPlacement {
                // The Promises section's own empty state: glyph above the title.
                MeetPromisesEmptyState(detail: "Promises made at this meeting will appear here.",
                                       measurement: "meeting-promises-empty") { promises.startNew(cardID: cardID) }
                    .frame(maxWidth: .infinity)
            }.padding(.top, MeetLayout.transcriptEmptyTop - MeetLayout.emptyTop - MeetSpace.s250)
        } else {
            VStack(alignment: .leading, spacing: MeetSpace.s050) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: .zero) {
                        MeetPromiseGroupHeader(direction: group.direction, count: group.promises.count, showsChevron: false,
                                               add: { promises.startNew(direction: group.direction, cardID: cardID) })
                        ForEach(group.promises) { promise in
                            MeetPromiseRow(promise: promise, due: promises.dueChip(promise), urgency: promises.urgency(promise),
                                           counterpart: promises.counterpart(promise), showsMeeting: false, compact: true,
                                           statuses: promises.statuses, open: { promises.present(promise.id) }, setStatus: { promises.setStatus($0, for: promise.id) })
                        }
                    }
                }
            }.meetShellMeasurement("meeting-promises")
        }
    }
}
