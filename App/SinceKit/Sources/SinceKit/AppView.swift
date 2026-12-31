import SwiftUI
import AppKit

public struct MeetView: View {
    @State private var model: MeetModel
    @State private var calendars: CalendarModel
    @StateObject private var general: GeneralSettingsModel
    @StateObject private var navigation: SidebarCoordinator
    @State private var people: PeopleModel
    @State private var promises: PromisesModel
    @State private var companies: CompaniesModel
    @State private var spaces: SpacesModel
    @State private var profile: OwnerProfileModel
    /// The app's agent channel (nil in previews and tests without a session).
    @State private var agent: AgentConnection?
    private var syncSources: MeetSyncSources { MeetSyncSources(model: model, calendars: calendars, agent: agent) }
    private var searchAction: (() -> Void)? = nil
    @State private var fullScreen = false
    private var recording: RecordingSettings? { model.recordingSettings }
    @State private var section: MeetSettingsSection = .general
    @Environment(\.meetNativeControls) private var nativeControls
    @Environment(\.undoManager) private var undoManager
    public init() {
        _ = MeetTypography.registered
        let model = MeetModel()
        _model = State(initialValue: model)
        _calendars = State(initialValue: CalendarModel.live())
        _general = StateObject(wrappedValue: GeneralSettingsModel.live())
        let people = PeopleModel.app()
        _people = State(initialValue: people)
        let promises = PromisesModel.app()
        promises.people = people
        _promises = State(initialValue: promises)
        _companies = State(initialValue: CompaniesModel.app(people: people))
        model.spaces.people = people; model.spaces.promises = promises
        _spaces = State(initialValue: model.spaces)
        Self.shareUndo(model.undo, spaces: model.spaces, people: people, promises: promises)
        let profile = OwnerProfileModel.app()
        promises.profile = profile
        _profile = State(initialValue: profile)
        _navigation = StateObject(wrappedValue: SidebarCoordinator(route: .home) { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    }
    public init(model: MeetModel, calendars: CalendarModel? = nil, general: GeneralSettingsModel? = nil, people: PeopleModel? = nil,
                promises: PromisesModel? = nil, companies: CompaniesModel? = nil, profile: OwnerProfileModel? = nil, spaces: SpacesModel? = nil,
                agent: AgentConnection? = nil) {
        _ = MeetTypography.registered
        _agent = State(initialValue: agent)
        _model = State(initialValue: model)
        _calendars = State(initialValue: calendars ?? CalendarModel.preview(timeZone: model.timeZone))
        _general = StateObject(wrappedValue: general ?? GeneralSettingsModel.preview())
        let people = people ?? PeopleModel.app()
        _people = State(initialValue: people)
        let promises = promises ?? PromisesModel.app()
        if promises.people == nil { promises.people = people }
        _promises = State(initialValue: promises)
        let companies = companies ?? CompaniesModel.app(people: people)
        _companies = State(initialValue: companies)
        // The window's Spaces model follows the database with the feed; renders pass their own.
        let spaces = spaces ?? model.spaces
        if spaces.people == nil { spaces.people = people }
        if spaces.promises == nil { spaces.promises = promises }
        _spaces = State(initialValue: spaces)
        Self.shareUndo(model.undo, spaces: spaces, people: people, promises: promises)
        let profile = profile ?? OwnerProfileModel()
        if promises.profile == nil { promises.profile = profile }
        _profile = State(initialValue: profile)
        let route: MeetRoute = model.selectedNote.map { .note($0.id.uuidString) }
            ?? (spaces.isActive ? spaces.selectedSpaceID.map { .space($0.uuidString) } ?? .inbox
                : promises.isActive ? promises.selectedPromiseID.map { .promise($0.uuidString) } ?? .promises
                : companies.isActive ? companies.selectedCompanyID.map { .company($0.uuidString) } ?? .companies
                : people.isActive ? people.selectedPersonID.map { .person($0.uuidString) } ?? .people : .home)
        _navigation = StateObject(wrappedValue: SidebarCoordinator(route: route) { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    }
    init(model: MeetModel, calendars: CalendarModel? = nil, navigation: SidebarCoordinator, searchAction: (() -> Void)? = nil) {
        self.init(model: model, calendars: calendars)
        _navigation = StateObject(wrappedValue: navigation)
        self.searchAction = searchAction
    }
    init(model: MeetModel, initialSettings: MeetSettingsSection, general: GeneralSettingsModel? = nil,
         promises: PromisesModel? = nil, companies: CompaniesModel? = nil, spaces: SpacesModel? = nil) {
        self.init(model: model, general: general, promises: promises, companies: companies, spaces: spaces)
        model.openSettings()
        _section = State(initialValue: initialSettings)
        _navigation = StateObject(wrappedValue: SidebarCoordinator(route: .settings) { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    }
    /// One undo for the window: each section model records its actions into it.
    private static func shareUndo(_ undo: MeetUndo, spaces: SpacesModel, people: PeopleModel, promises: PromisesModel) {
        spaces.undo = undo; people.undo = undo; promises.undo = undo
    }
    private var route: MeetRoute {
        if model.settingsPresented { return .settings }
        if let note = model.selectedNote { return .note(note.id.uuidString) }
        if spaces.isActive { return spaces.selectedSpaceID.map { .space($0.uuidString) } ?? .inbox }
        if promises.isActive { return promises.selectedPromise.map { .promise($0.id.uuidString) } ?? .promises }
        if companies.isActive { return companies.selectedCompany.map { .company($0.id.uuidString) } ?? .companies }
        guard people.isActive else { return .home }
        return people.selectedPerson.map { .person($0.id.uuidString) } ?? .people
    }
    private var windowLayout: MeetWindowLayout {
        route.isNote ? .note : .home
    }
    public var body: some View {
        let _ = MeetRenderProbe.hit("MeetView")
        MeetRoot(searchPresented: model.searchPresented, layoutKind: windowLayout) {
            Group {
                if nativeControls {
                    MeetSplitView(navigation: navigation, appStorage: model.defaults, faviconStore: model.faviconStore) { sidebar } content: { mainPanel }
                } else {
                    // Render the same columns without an AppKit controller in image tests.
                    HStack(spacing: .zero) {
                        if !navigation.isCollapsed { sidebar }
                        mainPanel
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if !fullScreen {
                    MeetTrafficLights()
                        .meetShellMeasurement("traffic-lights")
                        .padding(.leading, windowLayout.trafficLightsOrigin.x)
                        .padding(.top, windowLayout.trafficLightsOrigin.y).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if route.isMainSection {
                    MeetToolbarControls(toggleSidebar: navigation.toggleOnHome, searchAction: searchAction ?? model.openSearch, collapsed: navigation.isCollapsed)
                        .padding(.leading, navigation.isCollapsed ? (fullScreen ? MeetSpace.s200 : MeetWindowChromeMetrics.collapsedToolbarLeading) : MeetWindowChromeMetrics.toolbarLeading)
                        .padding(.top, MeetSize.rowGap)
                }
            }
        }
        // Every window over a scrim comes and goes through MeetModal.
        .overlay {
            MeetModal(model.settingsPresented ? nil : promises.modalPromise) { PromiseModalScreen(promises: promises, promise: $0) }
        }
        .overlay { MeetModal(model.settingsPresented ? nil : promises.draft) { NewPromiseSheet(promises: promises, last: $0) } }
        // Also over Settings: Settings › Spaces opens New space and Delete space.
        .overlay { SpacesOverlays(spaces: spaces) }
        // The Undo toast sits under the dialogs and search.
        .overlay(alignment: .bottom) {
            VStack(spacing: MeetSpace.s100) {
                MeetUndoToast(undo: model.undo)
                if let controller = model.recordings {
                    RecordingControls(controller: controller, showInWindow: model.recordingPanel.showInWindow)
                }
            }
        }
        .overlay { MeetSearchPresentation(isPresented: model.searchPresented) { SearchScreen(model: model) } }
        .overlay {
            MeetModal(model.pendingRecordingDeletion) { request in
                RecordingDeletionDialog(request: request, cancel: { model.pendingRecordingDeletion = nil },
                                        confirm: { Task { await model.confirmRecordingDeletion() } })
            }
        }
        .overlay {
            MeetModal(model.pendingDocumentDeletion.map { (document: $0, meetings: model.documentMeetingTitles($0)) }) { shown in
                MeetDocumentDeleteOverlay(title: shown.document.displayTitle, meetings: shown.meetings,
                    cancel: model.cancelDocumentDeletion, delete: { Task { await model.confirmDocumentDeletion() } })
            }
        }
        .overlay { SettingsDeleteOverlays(companies: companies, promises: promises) }
        // Over a promise too: «Restore until …» opens the source meeting's list (screen 12).
        .overlay {
            MeetModal(model.settingsPresented ? nil : model.restoreTrimmed) { RestoreTrimmedSheet(list: $0, done: model.closeRestoreTrimmed) }
        }
        // «Trim or split» (screens 02–07) over the open meeting.
        .overlay { MeetModal(model.settingsPresented ? nil : model.trimEditor) { TrimEditorSheet(editor: $0) } }
        .overlay {
            MeetModal(model.recordingPanel.showInWindow ? model.recordings.flatMap { c in c.problem.map { (c, $0, c.canRetryFailed) } } : nil) { error in
                RecordingErrorDialog(controller: error.0, message: error.1, canRetry: error.2) {
                    if model.openSettings() { section = .recording }
                }
            }
        }
        .background {
            if nativeControls {
                MeetWindowStateReader(fullScreen: $fullScreen, recordingPanel: model.recordingPanel)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { model.undo.manager = undoManager }
        .onChange(of: undoManager) { _, manager in model.undo.manager = manager }
        .environment(\.meetFullScreen, fullScreen)
        // Image renders (no AppKit columns) draw the resting places.
        .environment(\.meetSidebarMotion, nativeControls ? navigation.motion : nil)
        .environment(\.meetDocumentLinks, model.documentLinks)
        .environment(\.meetPromises, promises)
        .environment(\.meetSpaces, spaces)
        .environment(\.meetOwner, profile)
        .environment(\.meetLinkDrafts, model.linkDrafts)
        .environment(\.meetFaviconStore, model.faviconStore)
        .defaultAppStorage(model.defaults)
        // People changes (any card write) reach the participant chips, not this body.
        .modifier(MeetParticipantScope(people: people, link: { participantLink(revision: $0) }))
        .onChange(of: model.days, initial: true) { _, _ in
            // SwiftUI may build MeetView more than once and keep only one set of @State models:
            // wire the kept ones, so Inbox Accept and Decline write through the database store
            // and every section records into the window's undo.
            spaces.people = people; spaces.promises = promises; promises.people = people
            Self.shareUndo(model.undo, spaces: spaces, people: people, promises: promises)
            people.syncContext(disabledIDs: calendars.preferences.disabledIDs, firstLaunch: model.feedFirstLaunch, timeZone: model.timeZone)
            people.attachDatabase(model.peopleDatabase)
            companies.syncContext(disabledIDs: calendars.preferences.disabledIDs, firstLaunch: model.feedFirstLaunch, timeZone: model.timeZone)
            companies.attachDatabase(model.peopleDatabase)
            promises.attachDatabase(model.peopleDatabase, feed: { [weak model] in model?.feedItems ?? [] },
                                    card: { [weak model] id in model?.storedCard(id) }, feedItem: { [weak model] id in model?.feedItem(id) })
            profile.attachDatabase(model.peopleDatabase)
            promises.openRestoreTrimmed = { [weak model] recording in model?.openRestoreTrimmed(recording) }
            promises.openMeeting = { [weak model, weak people, weak companies, weak spaces] jump in
                people?.leave(); companies?.leave(); spaces?.leave()
                model?.openMeeting(at: jump)
            }
            promises.leaveMeeting = { [weak model, weak people, weak companies, weak spaces] in
                model?.selectedID = nil
                people?.leave(); companies?.leave(); spaces?.leave()
            }
        }
        .onChange(of: model.timeFormat, initial: true) { _, format in
            people.timeFormat = format
            companies.timeFormat = format
            spaces.timeFormat = format
            promises.timeFormat = format
        }
        .onChange(of: model.displayTimeZone, initial: true) { _, zone in
            if people.timeZone != zone { people.timeZone = zone }
            if companies.timeZone != zone { companies.timeZone = zone }
            if spaces.timeZone != zone { spaces.timeZone = zone }
            if promises.timeZone != zone { promises.timeZone = zone }
        }
        .onChange(of: calendars.liveEvents, initial: true) { _, events in
            people.syncUpcoming(events)
            profile.offerCalendar(events)
        }
        .onChange(of: route, initial: true) { _, next in
            withTransaction(Transaction(animation: nil)) { navigation.navigate(to: next) }
            markWindowProbeRoute()
        }
        .onChange(of: section) { _, _ in markWindowProbeRoute() }
        .onChange(of: model.searchPresented) { _, _ in markWindowProbeRoute() }
        // In the app the session owns the timers (they outlive a closed window);
        // a MeetView without a session (previews, tests) runs them while it is shown.
        .task {
            guard !model.runsInBackground else { return }
            model.configureTimeSettings(general)
            model.configureSummarySettings(general)
            calendars.configureTimeSettings(general)
            model.configureMeetings(calendars)
            await model.run()
        }
        .task { if !model.runsInBackground { await calendars.run() } }
        .onAppear { general.applySavedAppearance() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in general.refreshLogin() }
    }
    private func markWindowProbeRoute() {
        let name: String
        switch route {
        case .home: name = "Home"
        case .note: name = "Note"
        case .people: name = "People"
        case .person: name = "Person"
        case .promises: name = "Promises"
        case .promise: name = "Promise"
        case .companies: name = "Companies"
        case .company: name = "Company"
        case .inbox: name = "Inbox"
        case .space: name = "Space"
        case .settings: name = "Settings/" + section.rawValue
        }
        MeetWindowProbe.markRoute(name + (model.searchPresented ? "/Search" : ""))
    }
    private var sidebar: some View {
        MeetAppSidebar(settings: Binding(get: { model.settingsPresented }, set: model.setSettingsPresented), section: $section,
                       showsRecording: recording != nil, main: spaces.isActive ? spaces.selectedSpaceID.map(MeetMainSection.space) ?? .inbox
                        : promises.isActive ? .promises : companies.isActive ? .companies : people.isActive ? .people : .meetings,
                       spaces: spaces, syncIssue: syncSources.issue) { main in
            model.selectedID = nil
            switch main {
            case .meetings: people.leave(); promises.leave(); companies.leave(); spaces.leave()
            case .people: promises.leave(); companies.leave(); spaces.leave(); people.showList()
            case .promises: people.leave(); companies.leave(); spaces.leave(); promises.showList()
            case .companies: people.leave(); promises.leave(); spaces.leave(); companies.showList()
            case .inbox: people.leave(); promises.leave(); companies.leave(); spaces.showInbox()
            case .space(let id): people.leave(); promises.leave(); companies.leave(); spaces.open(id)
            }
        }
    }
    /// Participants on a meeting page open the person page.
    private func participantLink(revision: Int) -> MeetParticipantLink {
        MeetParticipantLink(participants: { [people] in people.participants(forCard: $0) }, directory: people.store, revision: revision) { [model, people, promises, companies, spaces] person in
            model.selectedID = nil
            MeetOpenDialogs.suppressSheetFocusRestore()
            promises.leave(); promises.dismissModal(); companies.leave(); spaces.leave()
            people.open(person.id)
        }
    }
    private var mainPanel: some View {
        MeetMainPanel(insetLeading: route.isNote || navigation.isCollapsed) {
            ZStack {
                // Keep the native Notes document mounted during Settings so undo,
                // caret and the responder survive the round trip.
                Group {
                    if let page = model.documentPage, let note = model.selectedNote {
                        // Keyed by the document: a context move (recording attach)
                        // keeps the same editor, caret and undo history.
                        DocumentPageScreen(model: model, page: page, note: note).id(page.id)
                    } else if let note = model.selectedNote {
                        NotePageScreen(model: model, note: note).id(note.id)
                    } else if !model.settingsPresented, spaces.isActive {
                        // Reads the space list in its own body: a rename redraws the page, not the window.
                        SpacesSection(spaces: spaces, collapsed: navigation.isCollapsed, fullScreen: fullScreen,
                                      pageActive: !model.settingsPresented && !model.searchPresented,
                                      openMeeting: { id in model.selectedID = id },
                                      openPerson: { id in spaces.leave(); people.open(id) },
                                      openPromise: { id in promises.present(id) })
                    } else if !model.settingsPresented, promises.isActive {
                        if let promise = promises.selectedPromise {
                            PromisePageScreen(promises: promises, promise: promise, collapsed: navigation.isCollapsed, fullScreen: fullScreen)
                                .id(promise.id)
                        } else {
                            VStack(spacing: .zero) {
                                MeetPromisesToolbar(collapsed: navigation.isCollapsed, fullScreen: fullScreen,
                                                    shortcutEnabled: !model.settingsPresented && !model.searchPresented) { promises.startNew() }
                                PromisesListScreen(promises: promises)
                            }
                        }
                    } else if !model.settingsPresented, companies.isActive {
                        if let company = companies.selectedCompany {
                            CompanyPageScreen(companies: companies, company: company, collapsed: navigation.isCollapsed, fullScreen: fullScreen,
                                              openMeeting: { id in model.selectedID = id },
                                              openPerson: { id in companies.leave(); people.open(id) }).id(company.id)
                        } else {
                            VStack(spacing: .zero) {
                                MeetSectionToolbar(title: "Companies", collapsed: navigation.isCollapsed, fullScreen: fullScreen)
                                MeetPage(kind: .home) { CompaniesListScreen(companies: companies) }
                            }
                        }
                    } else if !model.settingsPresented, people.isActive {
                        if let person = people.selectedPerson {
                            PersonPageScreen(people: people, companies: companies, person: person, collapsed: navigation.isCollapsed, fullScreen: fullScreen) { id in
                                model.selectedID = id
                            }.id(person.id)
                        } else {
                            VStack(spacing: .zero) {
                                MeetSectionToolbar(title: "People", collapsed: navigation.isCollapsed, fullScreen: fullScreen)
                                MeetPage(kind: .home) { PeopleListScreen(people: people) }
                            }
                        }
                    } else if !model.settingsPresented {
                        VStack(spacing: .zero) {
                            MeetMeetingsToolbar(model: model, collapsed: navigation.isCollapsed, fullScreen: fullScreen)
                            MeetPage(kind: .home) { HomeScreen(model: model, calendars: calendars) }
                        }
                    }
                }
                .opacity(model.settingsPresented ? 0 : 1)
                .allowsHitTesting(!model.settingsPresented)
                .accessibilityHidden(model.settingsPresented)
                if model.settingsPresented {
                    MeetPage(kind: .settings) {
                        switch section {
                        case .profile: ProfileScreen(profile: profile)
                        case .general: GeneralScreen(model: general, sync: syncSources)
                        case .calendars: CalendarsScreen(model: calendars, spaces: spaces)
                        case .labels: LabelsSettingsScreen(companies: companies)
                        case .spaces:
                            SpacesSettingsScreen(spaces: spaces) { id in
                                model.selectedID = nil
                                people.leave(); promises.leave(); companies.leave()
                                model.setSettingsPresented(false)
                                spaces.open(id)
                            }
                        case .integrations: PlaudScreen(model: model)
                        case .recording:
                            if let recording { RecordingScreen(model: recording) }
                        case .summary: SummarySettingsScreen(model: general)
                        case .storage: StorageScreen(model: model)
                        case .promiseStatuses: PromiseStatusesSettingsScreen(promises: promises)
                        }
                    }
                    .background {
                        MeetDialogHost(kind: .settings, dismiss: dismissSettings, escapeDismisses: true) { window in
                            MeetOpenDialogs.topLayer(searchPresented: model.searchPresented,
                                                     settingsPresented: model.settingsPresented, in: window) == .settings
                        }.allowsHitTesting(false)
                    }
                }
            }
        }
    }
    private func dismissSettings() {
        if promises.statusRenameErrorID != nil {
            promises.clearStatusError()
        } else if companies.labelRenameErrorID != nil {
            companies.clearError()
        } else {
            model.closeSettings()
        }
    }
}

/// Window overlays for Settings › Labels and Promise statuses delete confirmations;
/// reads their pending IDs here so opening a dialog does not re-render `MeetView`.
private struct SettingsDeleteOverlays: View {
    let companies: CompaniesModel
    let promises: PromisesModel
    var body: some View {
        // Counts are read into the item, so a leaving window keeps its text.
        MeetModal(companies.pendingLabelDeletion.flatMap { id in companies.label(id).map { (id, $0.name, companies.labelCounts[id] ?? 0) } }) { label in
            MeetLabelDeleteOverlay(name: label.1, people: label.2,
                                   cancel: { companies.pendingLabelDeletion = nil }) {
                companies.pendingLabelDeletion = nil
                companies.deleteLabel(label.0)
            }
        }
        MeetModal(promises.pendingStatusDeletion.flatMap { id in promises.statuses.first { $0.id == id }.map { ($0, promises.statusCounts[id] ?? 0) } }) { shown in
            let status = shown.0
            MeetPromiseStatusDeleteOverlay(status: status, count: shown.1, others: promises.statuses.filter { $0.id != status.id },
                                           cancel: { promises.pendingStatusDeletion = nil }) { replacement in
                promises.pendingStatusDeletion = nil
                promises.deleteStatus(status.id, movingTo: replacement.id)
            }
        }
    }
}

/// Reads `people.revision` in its own body, so a People store change re-renders this
/// modifier and the views reading `meetParticipantLink`, not the whole window.
private struct MeetParticipantScope: ViewModifier {
    let people: PeopleModel
    let link: (Int) -> MeetParticipantLink
    func body(content: Content) -> some View {
        content.environment(\.meetParticipantLink, link(people.revision))
    }
}
