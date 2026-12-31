import AppKit
import SwiftUI

// MARK: - Space page

/// As the company page: app sidebar stays, crumb in the top bar, icon + name +
/// description, open promises and meetings by day in the column; Context, Resources and
/// People cards on the right.
struct SpacePageScreen: View {
    @Bindable var spaces: SpacesModel
    let space: SpaceRecord
    var collapsed = false
    var fullScreen = false
    var openMeeting: (UUID) -> Void = { _ in }
    var openPerson: (UUID) -> Void = { _ in }
    var openPromise: (UUID) -> Void = { _ in }
    var body: some View {
        // Delete confirmation asks over the whole window (`SpacesOverlays`), as the New space sheet does.
        MeetNotePage(back: {}, scrollIdentity: space.id,
                     sidebar: AnyView(SpaceSidebar(spaces: spaces, space: space, openPerson: openPerson)),
                     topBar: AnyView(MeetSpaceTopBar(space: space, collapsed: collapsed, fullScreen: fullScreen,
                                                    rename: { spaces.startRename(space.id) }, delete: { spaces.pendingDeletion = space.id }))) {
            SpaceColumn(spaces: spaces, space: space, openMeeting: openMeeting, openPromise: openPromise)
        }
    }
}

enum SpaceEditField: Hashable { case name, description, context }

struct SpaceColumn: View {
    @Bindable var spaces: SpacesModel
    let space: SpaceRecord
    var openMeeting: (UUID) -> Void
    var openPromise: (UUID) -> Void = { _ in }
    /// Renders: the icon picker open (F1a).
    var iconOpen = false
    @Environment(\.meetPromises) private var promisesModel
    @Environment(\.meetNarrowPanel) private var narrowPanel
    @State private var edit = InPlaceEditSession<SpaceEditField>()
    @State private var nameDraft = ""
    @State private var descriptionDraft = ""
    @State private var iconPresented = false
    @StateObject private var recents: RecentIcons
    init(spaces: SpacesModel, space: SpaceRecord, openMeeting: @escaping (UUID) -> Void,
         openPromise: @escaping (UUID) -> Void = { _ in }, iconOpen: Bool = false) {
        self.spaces = spaces
        self.space = space
        self.openMeeting = openMeeting
        self.openPromise = openPromise
        self.iconOpen = iconOpen
        _recents = StateObject(wrappedValue: RecentIcons(defaults: spaces.defaults))
    }
    var body: some View {
        let promises = spaces.openPromises(space.id)
        let days = spaces.days(for: space.id)
        let narrowEmpty = narrowPanel != nil && promises.isEmpty && days.isEmpty
        VStack(alignment: .leading, spacing: .zero) {
            if let error = spaces.loadError {
                MeetErrorBanner(title: "Cannot load spaces", detail: error, retry: spaces.retryLoad).padding(.bottom, MeetSpace.s250)
            }
            header
            // Only this page's writes: the New space sheet over it keeps its own error.
            MeetInlineError(message: spaces.error(for: .space(space.id))).padding(.top, MeetSpace.s100)
            if narrowEmpty, spaces.isLoaded(space.id) {
                narrowEmptyState.padding(.top, MeetPeopleMetrics.headerToFeed)
            }
            MeetNarrowPanelSlot()
            if !narrowEmpty {
                content(promises: promises, days: days).padding(.top, MeetPeopleMetrics.headerToFeed)
            }
        }
        .onChange(of: space.id) { oldID, _ in flushOnLeave(ownerID: oldID) }
        .onChange(of: spaces.renameRequest, initial: true) { _, request in
            guard request == space.id else { return }
            spaces.renameRequest = nil
            // After this update: opening another space clears `edit` in the same pass.
            let name = space.name
            DispatchQueue.main.async { begin(.name, name) }
        }
        .onChange(of: nameDraft) { _, _ in if edit.refused == .name { edit.refused = nil; spaces.clearError(.space(space.id)) } }
        .onChange(of: descriptionDraft) { _, _ in if edit.refused == .description { edit.refused = nil; spaces.clearError(.space(space.id)) } }
    }
    private var header: some View {
        let ownerID = space.id, token = edit.token
        return VStack(alignment: .leading, spacing: .zero) {
            MeetPageIconButton(label: "Change icon", open: iconPresented || iconOpen, action: { iconPresented.toggle() }) {
                MeetSpaceGlyph(space: space, size: MeetSpacesMetrics.headerGlyph)
            }.meetShellMeasurement("space-icon").padding(.bottom, MeetSpace.s100).padding(.trailing, MeetSpace.s100)
                .meetPopover(isPresented: $iconPresented, constrainToWindow: true) {
                    MeetNoteIconPicker(recents: recents, cardID: space.id, currentIcon: space.noteIcon, tileColor: space.tileColor,
                                       select: { spaces.setIcon($0, for: space.id) }, close: { iconPresented = false })
                }
            Group {
                if edit.field == .name {
                    MeetInPlaceTextEditor(text: $nameDraft, style: MeetType.docTitle, color: .textPrimary,
                                          placeholder: "Space name", limit: SpaceFieldLimit.name,
                                          accessibilityName: "Space name",
                                          tryCommit: { text, kind in commit(.name, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.name, ownerID: ownerID, token: token) })
                } else {
                    Text(space.name).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .meetEditTrigger("Rename") { begin(.name, space.name) }
                }
            }.padding(.top, MeetSpace.s150).meetShellMeasurement("space-name")
            Group {
                if edit.field == .description {
                    MeetInPlaceTextEditor(text: $descriptionDraft, style: MeetType.body.documentType, color: .textBody,
                                          placeholder: "Add a description…", limit: SpaceFieldLimit.description,
                                          accessibilityName: "Add a description…",
                                          tryCommit: { text, kind in commit(.description, ownerID: ownerID, token: token, text: text, kind: kind) },
                                          cancel: { cancel(.description, ownerID: ownerID, token: token) })
                } else {
                    Text(space.description.isEmpty ? "Add a description…" : space.description).meetText(.body)
                        .foregroundStyle((space.description.isEmpty ? MeetColor.textTertiary : .textBody).color)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .meetEditTrigger("Edit description") { begin(.description, space.description) }
                }
            }.padding(.top, MeetSpace.s050).meetShellMeasurement("space-description")
        }
    }
    @ViewBuilder private func content(promises: [Promise], days: [PersonMeetingDay]) -> some View {
        if promises.isEmpty && days.isEmpty {
            if spaces.isLoaded(space.id) { empty }
        } else {
            VStack(alignment: .leading, spacing: MeetPeopleMetrics.feedGroupGap) {
                if !promises.isEmpty {
                    VStack(alignment: .leading, spacing: MeetSpace.s025) {
                        MeetGroupLabel(title: "Open promises")
                        ForEach(promises) { promise in
                            MeetPromiseRow(promise: promise, due: promisesModel?.dueChip(promise), urgency: promisesModel?.urgency(promise) ?? .later,
                                           meeting: promisesModel?.meeting(promise),
                                           counterpart: promisesModel?.counterpart(promise) ?? PromiseCounterpart(person: nil, name: promise.personName),
                                           showsMeeting: false, compact: true, statuses: promisesModel?.statuses ?? PromiseStatus.defaults,
                                           open: { if let promisesModel { promisesModel.present(promise.id) } else { openPromise(promise.id) } },
                                           setStatus: { status in promisesModel?.setStatus(status, for: promise.id) })
                                .padding(.horizontal, -MeetSpace.s150)
                        }
                    }.meetShellMeasurement("space-promises")
                }
                LazyVStack(alignment: .leading, spacing: MeetPeopleMetrics.feedGroupGap) {
                    ForEach(days) { day in
                        VStack(alignment: .leading, spacing: MeetSpace.s025) {
                            MeetGroupLabel(title: spaces.dayLabel(day.date))
                            ForEach(day.meetings) { meeting in
                                MeetNoteRow(meeting: meeting, time: spaces.time(meeting.start),
                                            people: spaces.avatars(card: meeting.id)) { openMeeting(meeting.id) }
                            }
                        }
                    }
                }
            }
        }
    }
    /// «This space is empty for now» when completely empty, or «No meetings or promises yet»
    /// when people, resources or context are already present in the sidebar.
    static func emptyContent(hasSidebarContent: Bool) -> (title: String, detail: String) {
        if hasSidebarContent {
            ("No meetings or promises yet", "Meetings and promises from this space will appear here.")
        } else {
            ("This space is empty for now", "Add meetings, promises and people to this space.")
        }
    }
    static func emptyState(spaces: SpacesModel, space: SpaceRecord, layout: MeetEmptyState.Layout = .stacked) -> MeetEmptyState {
        let copy = emptyContent(hasSidebarContent: spaces.hasSidebarContent(space.id))
        return MeetEmptyState(title: copy.title, detail: copy.detail, lucide: "calendar",
                              button: "Open Inbox", layout: layout, action: spaces.showInbox)
    }
    private var empty: some View {
        Self.emptyState(spaces: spaces, space: space)
            .padding(.top, MeetSpace.s600 + MeetSpace.s200)
            .meetShellMeasurement("space-empty")
    }
    private var narrowEmptyState: some View {
        Self.emptyState(spaces: spaces, space: space, layout: .inline)
            .meetShellMeasurement("space-empty")
    }
    private func begin(_ field: SpaceEditField, _ value: String) {
        if let current = edit.field, current != field {
            let currentText = current == .name ? nameDraft : descriptionDraft
            guard commit(current, ownerID: edit.ownerID ?? space.id, token: edit.token, text: currentText, kind: .blur) else { return }
        }
        spaces.clearError(.space(space.id))
        if field == .name { nameDraft = value } else { descriptionDraft = value }
        edit.begin(field, ownerID: space.id, base: value)
    }
    private func cancel(_ field: SpaceEditField, ownerID: UUID, token: UUID) {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return }
        edit.clear(); spaces.clearError(.space(ownerID))
    }
    private func flushOnLeave(ownerID: UUID) {
        if let field = edit.field, edit.ownerID == ownerID, edit.refused != field {
            _ = save(field, ownerID: ownerID, text: field == .name ? nameDraft : descriptionDraft)
        }
        edit.clear(); spaces.clearError(.space(ownerID))
    }
    @discardableResult private func save(_ field: SpaceEditField, ownerID: UUID, text: String) -> Bool {
        switch field {
        case .name: return text == edit.base || spaces.rename(ownerID, to: text)
        case .description:
            guard text != edit.base else { return true }
            if spaces.setDescription(text, for: ownerID, base: edit.base) { return true }
            // Refused (the agent changed it meanwhile): keep the draft; saving again replaces the newer value.
            edit.base = spaces.space(ownerID)?.description ?? edit.base
            return false
        case .context: return true
        }
    }
    @discardableResult private func commit(_ field: SpaceEditField, ownerID: UUID, token: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
        guard edit.matches(field, ownerID: ownerID, token: token) else { return true }
        if kind == .blur, edit.refused == field { edit.clear(); return true }
        guard save(field, ownerID: ownerID, text: text) else { edit.refused = field; return false }
        edit.clear(); return true
    }
}

/// Right column: Context (edited in place), Resources (+ add) and People (role and
/// meeting count, Add person).
struct SpaceSidebar: View {
    @Bindable var spaces: SpacesModel
    let space: SpaceRecord
    var openPerson: (UUID) -> Void
    /// Preview/test hooks: Context in edit and the Add resource popover.
    var editingContext = false
    @State private var editing = false
    @State private var editingOwnerID: UUID?
    @State private var editSession = UUID()
    @State private var refused = false
    @State private var draft = ""
    /// The context the edit started from.
    @State private var base = ""
    private struct ActiveResourceEditor {
        let key: LinkDraftKey
        let resourceID: UUID?
        let editor: NoteLinkEditor
    }
    @State private var resourceEditor: ActiveResourceEditor?
    @State private var addingPerson = false
    @Environment(\.meetLinkDrafts) private var linkDrafts
    var body: some View {
        let resources = spaces.resources(space.id)
        let people = spaces.peopleRows(space.id)
        let ownerID = space.id
        let session = editSession
        VStack(alignment: .leading, spacing: MeetNoteSidebarMetrics.cardGap) {
            MeetSidebarCard {
                MeetSidebarCardHeader(title: "Context")
                Group {
                    if editing || editingContext {
                        MeetInPlaceTextEditor(text: editingContext && !editing ? .constant(space.context) : $draft, style: MeetType.docLabel, color: .textBody,
                                              placeholder: "Add context for you and the agent…", multiline: true, limit: SpaceFieldLimit.context,
                                              accessibilityName: "Context",
                                              tryCommit: { text, kind in commit(ownerID: ownerID, session: session, text: text, kind: kind) },
                                              cancel: { cancelContext(ownerID: ownerID, session: session) })
                    } else {
                        Text(space.context.isEmpty ? "Add context for you and the agent…" : space.context).meetDocumentText(MeetType.docLabel)
                            .foregroundStyle((space.context.isEmpty ? MeetColor.textTertiary : .textBody).color)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            .meetEditTrigger("Edit context") {
                                spaces.clearError(.context(space.id))
                                draft = space.context; base = space.context; editingOwnerID = space.id; editSession = UUID(); refused = false; editing = true
                            }
                    }
                    MeetInlineError(message: spaces.error(for: .context(space.id)), style: .caption).padding(.top, MeetSpace.s050)
                }.padding(.horizontal, MeetSpace.s150).padding(.bottom, MeetSpace.s075)
            }.meetShellMeasurement("space-context")
            MeetSidebarCard {
                MeetSpaceCardHeader(title: "Resources", count: resources.count, add: resources.isEmpty ? nil : openAddResource, addLabel: "Add resource")
                ForEach(resources) { resource in
                    MeetResourceRow(resource: resource, edit: { openEditResource(resource) }, remove: {
                        linkDrafts?.discard(for: .spaceResource(resource.id))
                        spaces.deleteResource(resource.id, space: space.id)
                    })
                }
                if resources.isEmpty { MeetSidebarAddRow(title: "Add resource", action: openAddResource) }
            }
            .meetPopover(isPresented: Binding(get: { resourceEditor != nil },
                                              set: { if !$0 { resourceEditor = nil } }),
                         alignment: .trailing, constrainToWindow: true, onCancel: cancelResourceEditor) {
                if let active = resourceEditor {
                    MeetResourceEditor(editor: active.editor, editing: active.resourceID != nil, save: { url, title in
                        try spaces.saveResource(active.resourceID, url: url, title: title, space: space.id)
                        linkDrafts?.discard(for: active.key)
                        resourceEditor = nil
                    }, cancel: cancelResourceEditor)
                }
            }
            .meetShellMeasurement("space-resources")
            MeetSidebarCard {
                MeetSpaceCardHeader(title: "People", count: people.count, add: people.isEmpty ? nil : { addingPerson = true }, addLabel: "Add person")
                ForEach(people) { row in
                    MeetSpacePersonRow(row: row, open: { openPerson(row.person.id) },
                                       remove: spaces.personSpaces[row.person.id] == space.id ? { spaces.removePerson(row.person.id, from: space.id) } : nil)
                }
                if people.isEmpty { MeetSidebarAddRow(title: "Add person") { addingPerson = true } }
            }
            .meetPopover(isPresented: $addingPerson, alignment: .trailing, constrainToWindow: true) {
                MeetSpacePersonMenu(people: spaces.candidates(for: space.id)) { id in addingPerson = false; spaces.addPerson(id, to: space.id) }
            }
            .meetShellMeasurement("space-people")
        }
        .frame(width: MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing, alignment: .topLeading)
        .onChange(of: space.id) { oldID, _ in
            if editing, editingOwnerID == oldID, !refused {
                let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != base { _ = spaces.setContext(draft, for: oldID, base: base) }
            }
            editing = false; editingOwnerID = nil; refused = false; editSession = UUID(); resourceEditor = nil
            spaces.clearError(.context(oldID))
        }
        .onChange(of: draft) { _, _ in if refused { refused = false; spaces.clearError(.context(space.id)) } }
    }
    private func openAddResource() {
        let key = LinkDraftKey.space(space.id)
        let editor = linkDrafts?.editor(for: key) ?? NoteLinkEditor()
        resourceEditor = ActiveResourceEditor(key: key, resourceID: nil, editor: editor)
    }
    private func openEditResource(_ resource: SpaceResource) {
        let key = LinkDraftKey.spaceResource(resource.id)
        let editor = linkDrafts?.editor(for: key, linkID: resource.id, url: resource.url, title: resource.title)
            ?? NoteLinkEditor(linkID: resource.id, url: resource.url, title: resource.title)
        resourceEditor = ActiveResourceEditor(key: key, resourceID: resource.id, editor: editor)
    }
    private func cancelResourceEditor() {
        if let active = resourceEditor { linkDrafts?.discard(for: active.key) }
        resourceEditor = nil
    }
    private func cancelContext(ownerID: UUID, session: UUID) {
        guard editing, editingOwnerID == ownerID, editSession == session else { return }
        editing = false; editingOwnerID = nil; refused = false; editSession = UUID()
        spaces.clearError(.context(ownerID))
    }
    private func commit(ownerID: UUID, session: UUID, text: String, kind: MeetInPlaceTextEditor.CommitKind) -> Bool {
        guard editing, editingOwnerID == ownerID, editSession == session else { return true }
        if kind == .blur, refused { editing = false; editingOwnerID = nil; refused = false; editSession = UUID(); return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != base else { editing = false; editingOwnerID = nil; editSession = UUID(); return true }
        if spaces.setContext(text, for: ownerID, base: base) {
            editing = false; editingOwnerID = nil; refused = false; editSession = UUID(); return true
        }
        // Refused (the agent changed it meanwhile): keep the draft; saving again replaces the newer context.
        base = spaces.space(ownerID)?.context ?? base; refused = true; return false
    }
}

// MARK: - Inbox

/// Linear's Inbox: the list on the left, the selected meeting or promise on the right.
struct InboxScreen: View {
    @Bindable var spaces: SpacesModel
    var collapsed = false
    var fullScreen = false
    var pageActive = true
    var openMeeting: (UUID) -> Void = { _ in }
    var openPromise: (UUID) -> Void = { _ in }
    /// Preview/test hook: the Move to space menu open.
    var menuOpen = false
    /// M opens the Move to space picker of the selected meeting.
    @State private var moveOpen = false
    /// The list takes the keys: ↑/↓ or J/K, Return, A, D, M.
    @FocusState private var listFocused: Bool
    @State private var hadListFocus = false
    /// The Inbox had items since opening: Inbox zero plays its arrival once when cleared.
    @State private var hadItems = false
    /// Row chosen by a pointer click so `.onChange(of: selected?.id)` does not scroll it.
    @State private var clickedSelectionID: UUID?
    /// Bumped on keyboard navigation so boundary presses still scroll a clipped row into view.
    @State private var scrollRequest = 0
    private struct InboxListMode: Hashable { let filter: InboxFilter; let newestFirst: Bool }
    private var isPageOnTop: Bool { pageActive && MeetOpenDialogs.isPageOnTop() }
    var body: some View {
        let items = spaces.inboxItems
        let selected = spaces.selectedInboxItem
        HStack(spacing: .zero) {
            VStack(spacing: .zero) {
                InboxListBar(spaces: spaces, collapsed: collapsed, fullScreen: fullScreen)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: MeetBorder.thin) {
                            ForEach(items) { item in
                                MeetInboxRow(item: item, date: spaces.shortDate(item.date), selected: item.id == selected?.id) {
                                    if item.id != selected?.id { clickedSelectionID = item.id }
                                    spaces.inboxSelection = item.id; listFocused = true
                                }.id(item.id).meetListRow()
                            }
                        }.padding(MeetSpace.s075)
                        // A sorted row fades out and the rows below slide up; filter/sort snaps.
                        .meetListChanges(items.map(\.id), instant: InboxListMode(filter: spaces.inboxFilter, newestFirst: spaces.inboxNewestFirst))
                    }
                    // Keep the selected row visible for keyboard, triage, undo, filter and order changes.
                    .onChange(of: selected?.id) { _, id in
                        moveOpen = false
                        if let id, id == clickedSelectionID { clickedSelectionID = nil; return }
                        clickedSelectionID = nil
                        if let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: spaces.inboxFilter) { _, _ in
                        clickedSelectionID = nil
                        if let id = spaces.selectedInboxItem?.id { proxy.scrollTo(id) }
                    }
                    .onChange(of: spaces.inboxNewestFirst) { _, _ in
                        clickedSelectionID = nil
                        if let id = spaces.selectedInboxItem?.id { proxy.scrollTo(id) }
                    }
                    .onChange(of: scrollRequest) { _, _ in
                        clickedSelectionID = nil
                        if let id = spaces.selectedInboxItem?.id { proxy.scrollTo(id) }
                    }
                }
                .focusable().focused($listFocused).focusEffectDisabled()
                .onMoveCommand { direction in
                    guard isPageOnTop else { return }
                    switch direction {
                    case .up: spaces.moveInboxSelection(by: -1); scrollRequest &+= 1
                    case .down: spaces.moveInboxSelection(by: 1); scrollRequest &+= 1
                    default: break
                    }
                }
                .onKeyPress(.return) {
                    guard isPageOnTop else { return .ignored }
                    open(selected); return .handled
                }
                .background(MeetKeyDownBridge(enabled: isPageOnTop && listFocused, handle: handle).allowsHitTesting(false))
                .accessibilityLabel("Inbox")
                .accessibilityHint("Up and down arrows or J and K move, Return opens, A accepts, D declines or keeps, M moves to a space")
            }.frame(width: MeetSpacesMetrics.inboxList)
                .overlay(alignment: .trailing) { MeetColor.borderSubtle.color.frame(width: MeetBorder.hairline) }
                .meetShellMeasurement("inbox-list")
            VStack(spacing: .zero) {
                if let error = spaces.loadError {
                    MeetErrorBanner(title: "Cannot load the Inbox", detail: error, retry: spaces.retryLoad).padding(MeetSpace.s200)
                }
                switch selected {
                case .card(let card)?: InboxCardPane(spaces: spaces, card: card, menuOpen: menuOpen, moveOpen: $moveOpen, openMeeting: openMeeting).id(card.id)
                case .promise(let item)?:
                    InboxPromisePane(spaces: spaces, item: item, openPromise: openPromise, openMeeting: openMeeting).id(item.id)
                case nil:
                    Color.clear.frame(height: MeetSize.topBar)
                    Spacer(minLength: 0)
                    InboxEmptyState(filter: spaces.inboxFilter, inboxIsEmpty: spaces.inboxCount == 0, arrive: hadItems)
                        .padding(.horizontal, MeetSpacesMetrics.inboxBodyInset)
                    Spacer(minLength: 0)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            if let selection = spaces.inboxSelection, !ids.contains(selection) { spaces.inboxSelection = ids.first }
            if !ids.isEmpty { hadItems = true }
        }
        .onChange(of: spaces.inboxCount, initial: true) { _, count in
            if count > 0 { hadItems = true }
        }
        .onAppear { listFocused = true }
        .onChange(of: moveOpen) { _, open in if !open { listFocused = true } }
        .onChange(of: listFocused, initial: true) { _, focused in
            if focused || isPageOnTop { hadListFocus = focused }
        }
        .onChange(of: isPageOnTop) { wasOnTop, nowOnTop in
            if !wasOnTop, nowOnTop, hadListFocus {
                DispatchQueue.main.async {
                    if isPageOnTop, hadListFocus { listFocused = true }
                }
            }
        }
    }
    private func handle(_ event: NSEvent) -> Bool {
        guard isPageOnTop, listFocused,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let key = (MeetGlassMenuController.asciiCharacter(for: event) ?? event.charactersIgnoringModifiers)?.lowercased().first
        else { return false }
        if event.isARepeat, [SpacesModel.InboxShortcut.accept, SpacesModel.InboxShortcut.decline, SpacesModel.InboxShortcut.move].contains(key) {
            return true
        }
        return handle(key)
    }
    private func handle(_ key: Character?) -> Bool {
        switch key {
        case "j": spaces.moveInboxSelection(by: 1); scrollRequest &+= 1
        case "k": spaces.moveInboxSelection(by: -1); scrollRequest &+= 1
        case SpacesModel.InboxShortcut.accept: spaces.acceptSelectedInboxItem()
        case SpacesModel.InboxShortcut.decline: spaces.declineSelectedInboxItem()
        case SpacesModel.InboxShortcut.move:
            guard case .card? = spaces.selectedInboxItem, spaces.hasSpaces else { return false }
            moveOpen = true
        default: return false
        }
        return true
    }
    private func open(_ item: InboxItem?) {
        switch item {
        case .card(let card)?: openMeeting(card.id)
        case .promise(let promise)?: openPromise(promise.id)
        case nil: break
        }
    }
}

/// «Inbox» with the filter and display menus.
private struct InboxListBar: View {
    @Bindable var spaces: SpacesModel
    var collapsed = false
    var fullScreen = false
    @State private var filterOpen = false
    @State private var displayOpen = false
    var body: some View {
        MeetPageBar(id: "inbox-list-bar", collapsed: collapsed, fullScreen: fullScreen, divider: true) {
            Text(spaces.inboxFilter == .all ? "Inbox" : "Inbox · " + spaces.inboxFilter.rawValue).meetText(.footnoteStrong)
                .foregroundStyle(MeetColor.textPrimary.color).lineLimit(1)
        } trailing: {
            MeetIconButton(label: "Filter", size: MeetSize.controlSm, active: filterOpen || spaces.inboxFilter != .all, action: { filterOpen.toggle() }) { MeetFilterGlyph() }
                .meetGlassMenu(isPresented: $filterOpen, width: MeetSelectMetrics.menuWidth, items: InboxFilter.allCases.map { filter in
                    MeetGlassMenuItem(id: "filter-" + filter.rawValue, title: filter.rawValue, icon: .check, selected: spaces.inboxFilter == filter) { spaces.inboxFilter = filter }
                }, label: "Filter")
            MeetIconButton(label: "Display options", size: MeetSize.controlSm, active: displayOpen, action: { displayOpen.toggle() }) {
                MeetLucideIcon(name: "sliders-horizontal", size: MeetSize.iconMd)
            }.meetGlassMenu(isPresented: $displayOpen, width: MeetSelectMetrics.menuWidth + MeetSpace.s400, items: [
                MeetGlassMenuItem(id: "newest", title: "Newest first", icon: .arrowDown, selected: spaces.inboxNewestFirst) { spaces.inboxNewestFirst = true },
                MeetGlassMenuItem(id: "oldest", title: "Oldest first", icon: .arrowUp, selected: !spaces.inboxNewestFirst) { spaces.inboxNewestFirst = false }
            ], label: "Display options")
        }
    }
}

/// A meeting without a space: Move to <suggested>, Move to space ⌄ with Keep in
/// Inbox, the agent's note and the summary (or how to get one).
struct InboxCardPane: View {
    @Bindable var spaces: SpacesModel
    let card: MeetingCard
    var menuOpen = false
    /// The Move to space picker; the Inbox opens it with M.
    @Binding var moveOpen: Bool
    var openMeeting: (UUID) -> Void
    /// Text checks render without the scroll view (ImageRenderer skips its content).
    var scrolls = true
    @State private var copied = false
    var body: some View {
        let proposal = spaces.proposal(forCard: card.id)
        let suggested = proposal?.space
        VStack(spacing: .zero) {
            MeetPageBar(id: "inbox-pane-bar", divider: true, besideSidebar: false) {
                EmptyView()
            } trailing: {
                if let suggested {
                    Button { spaces.acceptProposal(card: card.id) } label: {
                        HStack(spacing: MeetSpace.s075) {
                            MeetIconView(icon: .check, size: MeetSize.iconSm)
                            Text("Move to " + suggested.name).lineLimit(1).truncationMode(.tail)
                        }
                    }.buttonStyle(MeetButtonStyle(variant: .primary, size: .sm, horizontalPadding: MeetSpace.s125))
                        .help("Move to " + suggested.name + " · A").meetShellMeasurement("inbox-move-suggested")
                }
                Button { moveOpen.toggle() } label: {
                    HStack(spacing: MeetSpace.s075) {
                        MeetNoSpaceGlyph().frame(width: MeetSize.iconXs)
                        Text("Move to space").lineLimit(1)
                        MeetChevronDown().foregroundStyle(MeetColor.textSecondary.color)
                    }
                }.buttonStyle(MeetButtonStyle(variant: .secondary, size: .sm, active: moveOpen || menuOpen, horizontalPadding: MeetSpace.s125))
                    .fixedSize()
                    .help(suggested == nil ? "Move to space · M" : "Move to space · M, Keep in Inbox · D")
                    .meetPopover(isPresented: $moveOpen, alignment: .trailing, constrainToWindow: true) {
                        MeetSpaceMenu(spaces: spaces.spaces, selected: nil, suggested: suggested?.id, clearTitle: "Keep in Inbox") { id in
                            moveOpen = false
                            if let id { spaces.move(card: card.id, to: id) } else { spaces.keepInInbox(card: card.id) }
                        }
                    }
                    .meetShellMeasurement("inbox-move")
                    .layoutPriority(1)
            }
            InboxPaneBody(scrolls: scrolls) {
                MeetLucideIcon(name: card.meeting != nil ? "calendar" : "audio-lines", size: MeetSize.iconMd)
                    .foregroundStyle(MeetColor.textSecondary.color).frame(width: MeetSize.tile, height: MeetSize.tile, alignment: .leading)
                Button { openMeeting(card.id) } label: {
                    Text(card.title).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }.buttonStyle(.plain).padding(.top, MeetSpace.s200).accessibilityHint("Open meeting")
                MeetPromiseFlow(spacing: MeetSpace.s200) {
                    MeetInboxMeta(label: "Date", value: spaces.dateTime(card.date))
                    if let seconds = card.recording.map({ Double($0.durationSeconds) }) {
                        MeetInboxMeta(label: "Recording", value: SpacesModel.duration(seconds))
                    }
                }.padding(.top, MeetSpace.s150)
                // Move to space and Keep in Inbox say here why they did not work.
                MeetInlineError(message: spaces.error(for: .item(card.id))).padding(.top, MeetSpace.s150)
                if let proposal {
                    MeetAgentNote(space: proposal.space, reason: proposal.reason).padding(.top, MeetSpace.s250)
                }
                if let description = card.description {
                    Text(description).meetText(.body).foregroundStyle(MeetColor.textBody.color)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, MeetSpace.s150)
                }
                // The meeting's Summary, else how to get one.
                if let summary = spaces.summary(card.id), summary.hasContent {
                    SummaryDocument(summary: summary, signature: spaces.summarySignature(summary)).id(PreparedSummary.Key(summary))
                        .padding(.top, MeetSpace.s300).meetShellMeasurement("inbox-summary")
                } else {
                    MeetEmptyState(title: SummaryPresentation.emptyTitle, detail: SummaryPresentation.emptyDetail, icon: .objectDocument,
                                   button: "Copy prompt", copied: copied) { copyPrompt() }
                        .frame(maxWidth: .infinity).padding(.top, MeetSpace.s600 + MeetSpace.s200)
                }
            }
        }.meetShellMeasurement("inbox-card-pane")
    }
    private func copyPrompt() {
        let prompt = spaces.summaryPrompt?(card) ?? SummaryPresentation.prompt(title: card.title, date: spaces.dateTime(card.date), id: card.id)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        copied = true
    }
}

/// A new promise: Accept (→ Todo), Decline (→ Canceled), its properties and the quote.
struct InboxPromisePane: View {
    @Bindable var spaces: SpacesModel
    let item: PromiseListItem
    var openPromise: (UUID) -> Void
    var openMeeting: (UUID) -> Void
    var scrolls = true
    var body: some View {
        let promise = Promise(record: item.promise)
        let meeting = item.meetingTitle
        let space = promise.cardID.flatMap(spaces.space(forCard:))
        VStack(spacing: .zero) {
            MeetPageBar(id: "inbox-pane-bar", divider: true, besideSidebar: false) {
                EmptyView()
            } trailing: {
                Button { spaces.accept(promise: promise.id) } label: {
                    HStack(spacing: MeetSpace.s075) { MeetIconView(icon: .check, size: MeetSize.iconSm); Text("Accept").lineLimit(1) }
                }.buttonStyle(MeetButtonStyle(variant: .primary, size: .sm, horizontalPadding: MeetSpace.s125))
                    .fixedSize()
                    .help("Move to " + (spaces.promises?.acceptStatus.name ?? "Todo") + " · A").meetShellMeasurement("inbox-accept")
                Button { spaces.decline(promise: promise.id) } label: {
                    HStack(spacing: MeetSpace.s075) { MeetIconView(icon: .actionClose, size: MeetSize.iconSm); Text("Decline").lineLimit(1) }
                }.buttonStyle(MeetButtonStyle(variant: .secondary, size: .sm, horizontalPadding: MeetSpace.s125))
                    .fixedSize()
                    .help("Move to " + (spaces.promises?.declineStatus.name ?? "Canceled") + " · D").meetShellMeasurement("inbox-decline")
            }
            InboxPaneBody(scrolls: scrolls) {
                HStack(spacing: MeetSpace.s100) {
                    MeetPromiseStatusGlyph(status: promise.status, size: MeetSize.iconSm)
                    Text(promise.status.name + " · " + promise.direction.title).meetText(.footnote).foregroundStyle(MeetColor.textBody.color)
                }.accessibilityElement(children: .combine)
                Button { openPromise(promise.id) } label: {
                    Text(promise.title).meetDocumentText(MeetType.docTitle).foregroundStyle(MeetColor.textPrimary.color)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }.buttonStyle(.plain).padding(.top, MeetSpace.s150).accessibilityHint("Open promise")
                // Accept and Decline say here why they did not work.
                MeetInlineError(message: spaces.error(for: .item(promise.id))).padding(.top, MeetSpace.s150)
                MeetSidebarCard {
                    property("Person") {
                        HStack(spacing: MeetSpace.s075) {
                            let person = promise.personID.flatMap { spaces.people?.store.person(id: $0) } ?? item.person.map { Person(record: $0) }
                            MeetPersonAvatar(name: promise.personName, person: person, size: MeetSize.iconMd)
                            Text(promise.personName).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                        }
                    }
                    if let due = promise.dueDate.flatMap(spaces.due) {
                        property("Due") {
                            HStack(spacing: MeetSpace.s075) {
                                MeetIconView(icon: .objectCalendar, size: MeetSize.iconMd).foregroundStyle(MeetColor.textSecondary.color)
                                Text(due).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1)
                            }
                        }
                    }
                    if let meeting, let card = promise.cardID {
                        property("From meeting") {
                            Button { openMeeting(card) } label: {
                                HStack(spacing: MeetSpace.s075) {
                                    MeetLucideIcon(name: spaces.card(card).map { $0.meeting != nil } ?? true ? "calendar" : "audio-lines", size: MeetSize.iconMd)
                                        .foregroundStyle(MeetColor.textSecondary.color)
                                    Text(meeting).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1).truncationMode(.tail)
                                }
                            }.buttonStyle(.plain).accessibilityHint("Open meeting")
                        }
                    }
                    if let space {
                        property("Space") {
                            HStack(spacing: MeetSpace.s075) {
                                MeetSpaceGlyph(space: space)
                                Text(space.name).meetText(.footnote).foregroundStyle(MeetColor.textBody.color).lineLimit(1).truncationMode(.tail)
                            }
                        }
                    }
                }.padding(.top, MeetSpace.s250)
                if let quote = promise.quote {
                    VStack(alignment: .leading, spacing: MeetSpace.s150) {
                        Text("From the transcript" + (promise.quoteAt.map { " · " + PromiseQuoteTime.text($0) } ?? ""))
                            .meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                        Text("«\(quote)»").meetText(.body).foregroundStyle(MeetColor.textPrimary.color).fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, MeetSpace.s150)
                            .overlay(alignment: .leading) { MeetColor.borderStrong.color.frame(width: MeetBorder.thick) }
                    }.padding(.top, MeetSpace.s300).meetShellMeasurement("inbox-quote")
                }
            }
        }.meetShellMeasurement("inbox-promise-pane")
    }
    private func property<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(spacing: MeetSpace.s100) {
            Text(label).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).frame(width: MeetSpacesMetrics.propertyLabel, alignment: .leading)
            value()
            Spacer(minLength: 0)
        }.padding(.horizontal, MeetSpace.s150).frame(height: MeetNoteSidebarMetrics.row)
    }
}

/// Inbox zero: nothing left to sort. With a filter on and items left under the other one,
/// the state names what this filter has none of; «all caught up» only for an empty Inbox.
struct InboxEmptyState: View {
    var filter: InboxFilter = .all
    /// The whole Inbox (every filter) is empty.
    var inboxIsEmpty = true
    /// The owner just cleared it: the caught-up state arrives once.
    var arrive = false
    static func content(filter: InboxFilter, inboxIsEmpty: Bool) -> (title: String, detail: String) {
        switch (inboxIsEmpty, filter) {
        case (false, .promises): ("No promises to review", "New promises from your meetings show up here.")
        case (false, .meetings): ("No meetings to sort", "Meetings and recordings without a space show up here.")
        // Inbox zero uses one quiet line with no detail.
        default: ("You're all caught up", "")
        }
    }
    var body: some View {
        let content = Self.content(filter: filter, inboxIsEmpty: inboxIsEmpty)
        let caughtUp = content.detail.isEmpty
        MeetEmptyState(title: content.title, detail: content.detail, lucide: caughtUp ? "circle-check" : "inbox",
                       layout: .stacked, quiet: caughtUp)
            .meetCaughtUp(caughtUp && arrive)
            .meetShellMeasurement("inbox-empty")
    }
}

/// Shared body column of Inbox meeting and promise panes: up to 640 pt wide,
/// centred when wider and inset 16 pt on each side in narrow panes.
private struct InboxPaneBody<Content: View>: View {
    var scrolls = true
    @ViewBuilder var content: Content
    @State private var readingWidth = MeetSpacesMetrics.inboxBody
    var body: some View {
        MeetOptionalScroll(scrolls: scrolls) {
            VStack(alignment: .leading, spacing: .zero) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.meetReadingWidth, readingWidth)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if width > 0 { readingWidth = width }
                }
                .meetShellMeasurement("inbox-body")
                .frame(maxWidth: MeetSpacesMetrics.inboxBody, alignment: .leading)
                .padding(.horizontal, MeetSpacesMetrics.inboxBodyInset)
                .padding(.top, MeetSpace.s400).padding(.bottom, MeetSpace.s600)
                .frame(maxWidth: .infinity)
        }
    }
}

/// A scroll view, or the content alone for text checks.
struct MeetOptionalScroll<Content: View>: View {
    var scrolls = true
    @ViewBuilder var content: Content
    var body: some View {
        if scrolls { ScrollView { content } } else { content }
    }
}

/// «14:51» from seconds into the recording.
enum PromiseQuoteTime {
    static func text(_ seconds: Int) -> String {
        let hours = seconds / 3600, minutes = seconds % 3600 / 60, rest = seconds % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// The space page or the Inbox; reads the selected space in its own body.
struct SpacesSection: View {
    let spaces: SpacesModel
    var collapsed = false
    var fullScreen = false
    var pageActive = true
    var openMeeting: (UUID) -> Void = { _ in }
    var openPerson: (UUID) -> Void = { _ in }
    var openPromise: (UUID) -> Void = { _ in }
    var body: some View {
        if let space = spaces.selectedSpace {
            SpacePageScreen(spaces: spaces, space: space, collapsed: collapsed, fullScreen: fullScreen,
                            openMeeting: openMeeting, openPerson: openPerson, openPromise: openPromise).id(space.id)
        } else {
            InboxScreen(spaces: spaces, collapsed: collapsed, fullScreen: fullScreen, pageActive: pageActive,
                        openMeeting: openMeeting, openPromise: openPromise)
        }
    }
}

/// Window overlays that read Spaces state in their own body (New space, Delete space).
struct SpacesOverlays: View {
    let spaces: SpacesModel
    var body: some View {
        MeetModal(spaces.draft) { MeetNewSpaceSheet(spaces: spaces, last: $0) }
        MeetModal(spaces.space(spaces.pendingDeletion)) { space in
            MeetSpaceDeleteOverlay(name: space.name, cancel: { spaces.pendingDeletion = nil }) {
                spaces.pendingDeletion = nil
                spaces.delete(space.id)
            }
        }
    }
}
