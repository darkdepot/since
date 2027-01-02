import Foundation
import AppKit
import CloudKit
import SwiftUI
import Combine
import Observation
import GRDB
import OSLog
import SinceMeetings

@MainActor public protocol FeedPreferences: AnyObject {
    var firstLaunch: Date { get }
    var lastSync: Date? { get set }
    var lastFullScan: Date? { get set }
    var automaticSync: Bool { get set }
    var hasConnected: Bool { get set }
    /// Explicit owner choice for the Plaud integration on this Mac; nil until initialized.
    var plaudEnabled: Bool? { get set }
    /// The last failed Plaud sync, until one succeeds.
    var plaudFailure: SyncFailure? { get set }
    /// Recordings whose transcript could not be read, listed again after a relaunch.
    var unreadableRecordings: [StoredUnreadableRecording] { get set }
}

extension FeedPreferences {
    /// Previews and in-memory tests keep no failure across launches.
    public var plaudFailure: SyncFailure? { get { nil } set {} }
    public var unreadableRecordings: [StoredUnreadableRecording] { get { [] } set {} }
}

@MainActor public final class DefaultsFeedPreferences: FeedPreferences {
    public static let firstLaunchKey = "firstLaunch"
    public static let lastSyncKey = "lastSync"
    public static let lastFullScanKey = "lastFullScan"
    public static let automaticSyncKey = "automaticSync"
    public static let hasConnectedKey = "plaudHasConnected"
    public static let plaudEnabledKey = "plaudEnabled"
    public static let plaudFailureKey = "plaudFailure"
    public static let plaudUnreadableKey = "plaudUnreadable"
    private let defaults: UserDefaults
    public let firstLaunch: Date
    public init(defaults: UserDefaults = .standard, now: Date = Date()) {
        self.defaults = defaults
        firstLaunch = defaults.object(forKey: Self.firstLaunchKey) as? Date ?? now
        defaults.set(firstLaunch, forKey: Self.firstLaunchKey)
    }
    public var lastSync: Date? {
        get { defaults.object(forKey: Self.lastSyncKey) as? Date }
        set { defaults.set(newValue, forKey: Self.lastSyncKey) }
    }
    public var lastFullScan: Date? {
        get { defaults.object(forKey: Self.lastFullScanKey) as? Date }
        set { defaults.set(newValue, forKey: Self.lastFullScanKey) }
    }
    public var automaticSync: Bool {
        get { defaults.object(forKey: Self.automaticSyncKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.automaticSyncKey) }
    }
    public var hasConnected: Bool {
        get { defaults.bool(forKey: Self.hasConnectedKey) }
        set { defaults.set(newValue, forKey: Self.hasConnectedKey) }
    }
    public var plaudEnabled: Bool? {
        get { defaults.object(forKey: Self.plaudEnabledKey) as? Bool }
        set {
            if let newValue { defaults.set(newValue, forKey: Self.plaudEnabledKey) }
            else { defaults.removeObject(forKey: Self.plaudEnabledKey) }
        }
    }
    public var plaudFailure: SyncFailure? {
        get { defaults.defaultsDecoded(SyncFailure.self, forKey: Self.plaudFailureKey) }
        set { defaults.defaultsEncode(newValue, forKey: Self.plaudFailureKey) }
    }
    public var unreadableRecordings: [StoredUnreadableRecording] {
        get { defaults.defaultsDecoded([StoredUnreadableRecording].self, forKey: Self.plaudUnreadableKey) ?? [] }
        set { defaults.defaultsEncode(newValue.isEmpty ? nil : newValue, forKey: Self.plaudUnreadableKey) }
    }
}

public struct NoteDay: Identifiable, Equatable {
    public var id: Date { date }
    public let date: Date
    public let notes: [NoteFeedItem]
}

/// What the Meetings feed list draws. Publishes only when one of them changes.
@MainActor final class FeedDaysState: ObservableObject {
    @Published private(set) var days: [NoteDay] = []
    private(set) var presentation: AppModel.FeedPresentation?
    private(set) var timeFormat: TimeFormat = .twentyFourHour
    func update(days: [NoteDay], presentation: AppModel.FeedPresentation?, timeFormat: TimeFormat) {
        guard days != self.days || presentation != self.presentation || timeFormat != self.timeFormat else { return }
        self.presentation = presentation; self.timeFormat = timeFormat
        self.days = days
    }
}

public struct ImportDateRange: Sendable {
    public let from: Date
    public let through: Date
}

public enum NotePickerMode: Equatable {
    case meeting(UUID), recording(UUID)
}

/// The pointer/keyboard highlight of a list (search results, meeting picker). Kept
/// outside AppModel's @Published state: hovering re-renders only the list, not
/// every view that observes the model.
@MainActor final class ListHighlight<ID: Hashable>: ObservableObject {
    @Published var id: ID?
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private var keyboardMouseOrigin: NSPoint?
    func set(_ value: ID?) {
        keyboardMouseOrigin = nil
        if id != value { id = value }
    }
    func moveSet(_ value: ID?) {
        keyboardMouseOrigin = mouseLocation()
        if id != value { id = value }
    }
    func hover(_ value: ID?) {
        if let origin = keyboardMouseOrigin {
            let now = mouseLocation()
            if hypot(now.x - origin.x, now.y - origin.y) < 1 { return }
            keyboardMouseOrigin = nil
        }
        if id != value { id = value }
    }
}

public struct SearchScrollRequest: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let noteID: UUID
}

@MainActor @Observable public final class AppModel {
    nonisolated public static let syncInterval: TimeInterval = 15 * 60
    private static let agentLogger = Logger(subsystem: "SinceKit", category: "Agent")
    private static let meetingLogger = Logger(subsystem: "SinceKit", category: "Meetings")
    public private(set) var notes: [NoteRow] = [] { didSet { syncRecordingHighlight() } }
    /// Metadata, clock and settings each invalidate the cached combined projection.
    public private(set) var days: [NoteDay] = []
    public private(set) var feedItems: [NoteFeedItem] = [] {
        didSet {
            var index: [UUID: Int] = [:]
            for (offset, item) in feedItems.enumerated() where index[item.id] == nil { index[item.id] = offset }
            feedIndex = index
        }
    }
    /// Card id -> position in `feedItems` (first one, like `first(where:)`).
    @ObservationIgnored private var feedIndex: [UUID: Int] = [:]
    /// Since Spaces: spaces, card rows, proposals, Inbox promises and the open space
    /// page. Its database store is attached with the feed observation.
    public let spaces: SpacesModel
    /// Settings store shared with auxiliary UI controls such as recent icons.
    let defaults: UserDefaults
    /// Favicon store shared with company logos and link chips.
    let faviconStore: FaviconStore
    /// The window's undo: ⌘Z and the Undo toast; every section model records into it.
    public let undo = AppUndo()
    /// In-memory drafts for unfinished link forms across meetings, promises and spaces.
    let linkDrafts = LinkDraftStore()
    /// The Inbox counter (feed cards without a space plus triage promises); the
    /// Spaces model assigns it only when it changes.
    public var inboxCount: Int { spaces.inboxCount }
    /// Feed cards without a space, in feed order (the Inbox list).
    public var inboxCards: [NoteFeedItem] { spaces.inboxCards(from: feedItems) }
    private func refreshInboxCount() { spaces.refreshInboxCount() }
    private func attachSpaces() {
        spaces.feed = { [weak self] in self?.feedItems ?? [] }
        spaces.summary = { [weak self] id in try? self?.database?.summary(id) }
        spaces.summarySignature = { [weak self] summary in self?.summarySignature(summary) ?? "" }
        spaces.summaryPrompt = { [weak self] card in self?.summaryPrompt(for: card) ?? "" }
        if spaces.timeZone != displayTimeZone { spaces.timeZone = displayTimeZone }
        spaces.now = { [weak self] in self?.displayNow ?? Date() }
        spaces.attachDatabase(database, context: .init(disabledIDs: calendarModel?.preferences.disabledIDs ?? [],
                                                       firstLaunch: preferences.firstLaunch, timeZone: timeZone))
    }
    /// Latest database state with cards resolved off the main actor.
    private(set) var resolved = ResolvedMeetings.empty
    /// A stored card by id as `MeetingCardResolver.resolve` finds it (a meeting id also
    /// finds the recording that shows it), from the cards already resolved for the feed.
    func storedCard(_ id: UUID) -> MeetingCard? { resolved.cardsByID[id] ?? resolved.cardsByMeeting[id] }
    /// All recordings linked to this note's calendar meeting, own recordings first.
    func meetingRecordings(for note: NoteFeedItem) -> [NoteFeedItem] {
        guard note.recording != nil else { return [] }
        guard let meetingID = note.meeting?.id else { return [note] }
        var list = resolved.recordingsByMeeting[meetingID] ?? []
        if !list.contains(where: { $0.id == note.id }) {
            list.append(note)
            list.sort { a, b in
                let ownA = a.recording?.recordingID != nil, ownB = b.recording?.recordingID != nil
                if ownA != ownB { return ownA }
                let dateA = a.recording?.date ?? a.date, dateB = b.recording?.date ?? b.date
                return dateA == dateB ? a.id.uuidString < b.id.uuidString : dateA < dateB
            }
        }
        return list
    }
    /// A feed card by id through the feed's index (live calendar events included).
    func feedItem(_ id: UUID) -> NoteFeedItem? { feedIndex[id].map { feedItems[$0] } }
    /// The feed observation delivered its first value (it is fetched off the main thread,
    /// so the window can show before it: no empty state or Connect Plaud until then).
    public private(set) var feedLoaded = false
    private var meetingSnapshot: MeetingSnapshot { resolved.snapshot }
    /// What the feed's labels depend on besides the cards: display zone and day.
    struct FeedPresentation: Equatable { let zone: String; let day: Date }
    private(set) var feedPresentation: FeedPresentation?
    /// The feed list observes only this, not the whole model (dozens of unrelated @Published).
    let feedState = FeedDaysState()
    @ObservationIgnored private weak var calendarModel: CalendarModel?
    @ObservationIgnored private var meetingReconciler: MeetingReconciler?
    @ObservationIgnored private var displayNow: Date
    public private(set) var picker: NotePickerMode?
    public var pickerQuery = "" { didSet { resetMeetingHighlight(); resetRecordingHighlight() } }
    public private(set) var pickerEvents: [CalendarEvent] = [] { didSet { resetMeetingHighlight() } }
    let meetingHighlight = ListHighlight<CalendarEvent.Identity>()
    var highlightedMeetingID: CalendarEvent.Identity? { meetingHighlight.id }
    let recordingHighlight = ListHighlight<UUID>()
    var highlightedRecordingID: UUID? { recordingHighlight.id }
    public private(set) var pickerLoading = false
    public private(set) var pickerError: String?
    @ObservationIgnored private var pickerGeneration = UUID()
    public private(set) var authentication: PlaudAuthentication?
    public private(set) var busy = false
    /// The last failed Plaud sync with its time; survives a relaunch, cleared by a success.
    public private(set) var plaudFailure: SyncFailure?
    /// Observed mirror of `plaudPreviouslyConnected` so computed `plaudSyncState` notifies views.
    private var hasConnectedPlaud = false
    /// Pre-connection setup explanation shown on First Launch after an explicit sign-in attempt
    /// fails with an unconnected setup error, without recording a Plaud sync failure.
    private var signInSetupError: String?
    /// Runtime problem (missing Plaud tool, missing Node.js, or version mismatch) discovered when
    /// checking, connecting, or syncing Plaud; nil once the tool responds.
    public private(set) var plaudToolIssue: PlaudError?
    /// Since database-unavailable error surfaced when sync/import runs without an open database;
    /// never recorded as a Plaud sync failure.
    private(set) var databaseSyncError: String?
    /// Explicit Plaud sync state derived from `plaudFailure` and prior connection state.
    /// `.notConnected` is calm and never recorded as a sync failure.
    public var plaudSyncState: PlaudSyncState {
        guard plaudEnabled else { return .notConnected }
        if let plaudFailure { return .failed(plaudFailure) }
        return isPlaudConnected ? .ready : .notConnected
    }
    /// True once Plaud has ever connected on this Mac (persisted across launches).
    public var isPlaudConnected: Bool { hasConnectedPlaud || plaudPreviouslyConnected }
    /// Derived error message for Settings › Integrations and First Launch: Plaud sync failures always come
    /// from `plaudFailure`; transient database/sign-in setup messages stay separate from sync health.
    public var syncError: String? {
        guard plaudEnabled else { return databaseSyncError }
        return databaseSyncError ?? signInSetupError ?? plaudFailure.map { DSSyncSources.plaudFailureReason($0.message) }
    }
    public private(set) var databaseError: String?
    public private(set) var progress: ImportProgress?
    public private(set) var unreadableRecordings: [PlaudRecording] = []
    /// Why each recording in `unreadableRecordings` failed, by recording id.
    public private(set) var unreadableReasons: [String: PlaudError] = [:]
    public private(set) var importMessage: String?
    public private(set) var importDateRange: ImportDateRange?
    public private(set) var selectedTranscript: NoteTranscript = .processing
    /// Parsed off the main actor with the text (and cached by id + hash); set before
    /// `selectedTranscript` publishes, so a render never sees text without its lines.
    private(set) var selectedUtterances: [TranscriptUtterance]?
    /// The first read of a newly selected transcript is in flight (asynchronous).
    private(set) var transcriptLoading = false
    private func setTranscript(_ transcript: NoteTranscript, utterances: [TranscriptUtterance]? = nil) {
        selectedUtterances = utterances
        if selectedTranscript != transcript { selectedTranscript = transcript }
        if transcriptLoading { transcriptLoading = false }
    }
    public private(set) var selectedSummary: NoteSummary? {
        didSet {
            // Parsed once per summary write (id + writtenAt), not on every render of the page.
            guard let summary = selectedSummary, summary.hasContent else { preparedSummary = nil; return }
            if preparedSummary?.key != PreparedSummary.Key(summary) || preparedSummary?.summary != summary {
                preparedSummary = PreparedSummary(summary)
            }
        }
    }
    private(set) var preparedSummary: PreparedSummary?
    public private(set) var summaryError: String?
    public private(set) var selectedLinks: [NoteLink] = []
    public private(set) var linksError: String?
    public var selectedTab: NoteTab = .transcript {
        // The meeting page keeps the Notes editor mounted behind other tabs, so
        // leaving Notes saves instead of closing it; switching back reuses the editor.
        willSet { if selectedTab == .notes, newValue != .notes { notesModel?.saveReportingError() } }
    }
    @ObservationIgnored private var tabSelectionID: UUID?
    public private(set) var transcriptError: String?
    public private(set) var settingsPresented = false
    @ObservationIgnored private weak var settingsResponder: NSResponder?
    @ObservationIgnored private weak var settingsWindow: NSWindow?
    @ObservationIgnored private weak var searchResponder: NSResponder?
    @ObservationIgnored private weak var searchWindow: NSWindow?
    @ObservationIgnored private var searchNoteID: UUID?
    public private(set) var searchPresented = false
    public var searchQuery = "" { didSet { refreshSearch() } }
    public private(set) var searchResults: [NoteSearchResult] = []
    public private(set) var searchPending = false
    let searchHighlight = ListHighlight<UUID>()
    public var highlightedSearchID: UUID? { searchHighlight.id }
    /// Typing waits this long before the search runs (one observation per pause, not per key).
    static let searchDebounce: Duration = .milliseconds(200)
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    /// Enter during the typing pause: the search it runs off the main thread.
    @ObservationIgnored private var searchEnterTask: Task<Void, Never>?
    public private(set) var searchScrollRequest: SearchScrollRequest?
    public private(set) var searchError: String?
    public private(set) var renamingNoteID: UUID?
    public var titleDraft = "" {
        didSet {
            if titleDraft != oldValue, let id = renamingNoteID, renameFailures[id] != nil { renameFailures[id] = nil }
        }
    }
    private struct RenameFailure: Equatable { let draft: String; let message: String }
    private var renameFailures: [UUID: RenameFailure] = [:]
    public var renameError: String? { selectedID.flatMap { renameFailures[$0]?.message } }
    @ObservationIgnored private var originalTitle = ""
    @ObservationIgnored private(set) var titleEditSession = UUID()
    private func writeTarget(_ id: UUID) -> MeetingWriteTarget {
        // The text may have been cleared before the feed delivers the new snapshot.
        if selectedID == id, openCalendarPage?.id == id || resolved.snapshot.linkedCalendarPages.contains(id) {
            return .calendarPage(id)
        }
        return .reference(id.uuidString)
    }
    public func beginRenaming() {
        guard let note = selectedNote, renamingNoteID == nil else { return }
        _ = finishDescriptionEditing()
        guard editingDescriptionID == nil else { return }
        closeNotePicker()
        originalTitle = note.title
        titleDraft = renameFailures[note.id]?.draft ?? note.title
        titleEditSession = UUID()
        renamingNoteID = note.id
    }
    @discardableResult public func saveTitle() -> Bool {
        guard let id = renamingNoteID, id == selectedID else { return true }
        do {
            if titleDraft != originalTitle { try database?.updateCard(writeTarget(id), title: titleDraft, materializing: selectedNote?.meeting) }
            renameFailures[id] = nil
            clearTitleEditing()
            return true
        } catch {
            renameFailures[id] = RenameFailure(draft: titleDraft, message: headerMessage(error, field: "Title"))
            return false
        }
    }
    /// Focus loss and navigation never retry a write that already failed.
    @discardableResult public func finishTitleEditing() -> Bool {
        guard let id = renamingNoteID else { return true }
        if renameFailures[id] != nil { clearTitleEditing(); return true }
        return saveTitle()
    }
    @discardableResult func finishTitleEditing(for id: UUID, session: UUID, kind: DSInPlaceTextEditor.CommitKind = .blur) -> Bool {
        guard renamingNoteID == id, titleEditSession == session else { return true }
        return kind == .submit ? saveTitle() : finishTitleEditing()
    }
    public func cancelTitleEditing() {
        if let id = renamingNoteID ?? selectedID { renameFailures[id] = nil }
        clearTitleEditing()
    }
    func cancelTitleEditing(for id: UUID, session: UUID) {
        guard renamingNoteID == id, titleEditSession == session else { return }
        cancelTitleEditing()
    }
    public func escapeTitleEditing() { cancelTitleEditing() }
    public func retryTitle() {
        guard let note = selectedNote, let failure = renameFailures[note.id] else { return }
        do {
            try database?.updateCard(writeTarget(note.id), title: failure.draft, materializing: note.meeting)
            renameFailures[note.id] = nil
            if renamingNoteID == note.id { clearTitleEditing() }
        } catch { renameFailures[note.id] = RenameFailure(draft: failure.draft, message: headerMessage(error, field: "Title")) }
    }
    private func clearTitleEditing() {
        renamingNoteID = nil; titleDraft = ""; originalTitle = ""; titleEditSession = UUID()
    }
    public private(set) var editingDescriptionID: UUID?
    public var descriptionDraft = "" {
        didSet {
            if descriptionDraft != oldValue, let id = editingDescriptionID, descriptionFailures[id] != nil { descriptionFailures[id] = nil }
        }
    }
    private var descriptionFailures: [UUID: RenameFailure] = [:]
    public var descriptionError: String? { selectedID.flatMap { descriptionFailures[$0]?.message } }
    public private(set) var iconError: String?
    @ObservationIgnored private var originalDescription = ""
    @ObservationIgnored private(set) var descriptionEditSession = UUID()
    @ObservationIgnored private var headerFlushToken: UUID?
    @ObservationIgnored private var headerMoveToken: UUID?
    @ObservationIgnored private var pendingCardMove: CardIDChange?
    public func beginDescriptionEditing() {
        guard let note = selectedNote, editingDescriptionID == nil else { return }
        _ = finishTitleEditing()
        guard renamingNoteID == nil else { return }
        closeNotePicker()
        originalDescription = note.description ?? ""
        descriptionDraft = descriptionFailures[note.id]?.draft ?? originalDescription
        descriptionEditSession = UUID()
        editingDescriptionID = note.id
    }
    @discardableResult public func saveDescription() -> Bool {
        guard let id = editingDescriptionID, id == selectedID else { return true }
        do {
            if descriptionDraft != originalDescription {
                try database?.updateCard(writeTarget(id), description: descriptionDraft, materializing: selectedNote?.meeting)
            }
            descriptionFailures[id] = nil
            clearDescriptionEditing()
            return true
        } catch {
            descriptionFailures[id] = RenameFailure(draft: descriptionDraft, message: headerMessage(error, field: "Description"))
            return false
        }
    }
    @discardableResult public func finishDescriptionEditing() -> Bool {
        guard let id = editingDescriptionID, id == selectedID else { return true }
        if descriptionFailures[id] != nil { clearDescriptionEditing(); return true }
        return saveDescription()
    }
    @discardableResult func finishDescriptionEditing(for id: UUID, session: UUID, kind: DSInPlaceTextEditor.CommitKind = .blur) -> Bool {
        guard editingDescriptionID == id, descriptionEditSession == session else { return true }
        return kind == .submit ? saveDescription() : finishDescriptionEditing()
    }
    public func cancelDescriptionEditing() {
        if let id = editingDescriptionID ?? selectedID { descriptionFailures[id] = nil }
        clearDescriptionEditing()
    }
    func cancelDescriptionEditing(for id: UUID, session: UUID) {
        guard editingDescriptionID == id, descriptionEditSession == session else { return }
        cancelDescriptionEditing()
    }
    private func clearDescriptionEditing() {
        editingDescriptionID = nil; descriptionDraft = ""; originalDescription = ""; descriptionEditSession = UUID()
    }
    public func escapeHeaderEditing() {
        if renamingNoteID != nil || renameError != nil { cancelTitleEditing() }
        if editingDescriptionID != nil || descriptionError != nil { cancelDescriptionEditing() }
    }
    public func retryDescription() {
        guard let id = selectedID, let failure = descriptionFailures[id] else { return }
        do {
            try database?.updateCard(writeTarget(id), description: failure.draft, materializing: selectedNote?.meeting)
            descriptionFailures[id] = nil
            if editingDescriptionID == id { clearDescriptionEditing() }
        } catch { descriptionFailures[id] = RenameFailure(draft: failure.draft, message: headerMessage(error, field: "Description")) }
    }
    public func setCardIcon(_ icon: CardIcon) -> Bool {
        guard let note = selectedNote else { return false }
        do {
            try database?.updateCard(writeTarget(note.id), icon: icon, materializing: note.meeting)
            iconError = nil
            return true
        } catch { iconError = "Cannot save icon. " + error.localizedDescription; return false }
    }
    private func headerMessage(_ error: Error, field: String) -> String {
        if error is CardUpdateError { return "\(field) must be a single line of 200 characters or fewer." }
        return error.localizedDescription
    }
    /// Called by the same NotesModel.flush boundary before any identity transaction.
    /// Keep focus and reset the entry baseline only after the write succeeds.
    private func flushHeaderDrafts() throws {
        if let id = renamingNoteID, titleDraft != originalTitle {
            do {
                try database?.updateCard(writeTarget(id), title: titleDraft, materializing: selectedNote?.meeting)
                originalTitle = titleDraft; renameFailures[id] = nil
            } catch {
                renameFailures[id] = RenameFailure(draft: titleDraft, message: headerMessage(error, field: "Title")); throw error
            }
        }
        if let id = editingDescriptionID, descriptionDraft != originalDescription {
            do {
                try database?.updateCard(writeTarget(id), description: descriptionDraft, materializing: selectedNote?.meeting)
                originalDescription = descriptionDraft; descriptionFailures[id] = nil
            } catch {
                descriptionFailures[id] = RenameFailure(draft: descriptionDraft, message: headerMessage(error, field: "Description")); throw error
            }
        }
    }
    private func followHeader(from: UUID, to: UUID) {
        if renamingNoteID == from { renamingNoteID = to }
        if editingDescriptionID == from { editingDescriptionID = to }
        if let failure = renameFailures.removeValue(forKey: from) { renameFailures[to] = failure }
        if let failure = descriptionFailures.removeValue(forKey: from) { descriptionFailures[to] = failure }
        linkDrafts.move(from: .meeting(from), to: .meeting(to))
    }
    private func registerHeaderDrafts() {
        guard let notesModel else { return }
        headerFlushToken = notesModel.onFlush { [weak self] in
            try self?.flushHeaderDrafts()
            try self?.flushDocumentTitle()
        }
        headerMoveToken = notesModel.onCardIDChange { [weak self] change in
            guard let self else { return }
            self.followHeader(from: change.from, to: change.to)
            if self.selectedID == change.from {
                self.pendingCardMove = change
                self.followCommittedMove()
            }
        }
    }
    // The transaction can finish before the feed observes the new card.
    // Keep the meeting visible through intervening refreshes.
    private func followCommittedMove() {
        guard let move = pendingCardMove, resolved.cardsByID[move.to] != nil else { return }
        tabSelectionID = move.to
        followDocumentContext(to: move.to)
    }
    // Clearing a linked calendar page hides it from lists, but the editor still
    // owns that page until navigation or an actual card move.
    private var openCalendarPage: MeetingCard?
    public var selectedID: UUID? {
        willSet {
            if newValue != selectedID {
                pendingCardMove = nil
                if renamingNoteID != newValue { _ = finishTitleEditing(); clearTitleEditing() }
                if editingDescriptionID != newValue {
                    if let id = editingDescriptionID, descriptionFailures[id] == nil { _ = finishDescriptionEditing() }
                    clearDescriptionEditing()
                }
                // Following a recording attach keeps the open document mounted
                // (caret and undo stay); any other navigation closes it with a save.
                if !followingDocumentContext {
                    if documentPage != nil { closeDocumentPage() }
                    notesModel?.closeReportingError()
                }
                openCalendarPage = nil
                iconError = nil
                closeNotePicker()
            }
        }
        didSet {
            if selectedID != oldValue, tabSelectionID != selectedID { tabSelectionID = nil }
            if let jump = transcriptJump, jump.cardID != selectedID { transcriptJump = nil }
            updateSelection()
        }
    }
    /// A promise's «Said at the meeting» or transcript line: the meeting's transcript scrolled to the line.
    public private(set) var transcriptJump: PromiseJump?
    public func openMeeting(at jump: PromiseJump) {
        selectedID = jump.cardID
        tabSelectionID = jump.cardID
        selectedTab = .transcript
        transcriptJump = jump
    }
    /// A Coming up row: the meeting's card, stored on first open so its Notes,
    /// search and agent writes have a row. The tab follows `NoteTab.initial`
    /// (Notes until the meeting ends). A failed write still opens the live card.
    public func openUpcoming(_ event: CalendarEvent) {
        var id = event.meetingID
        if let database {
            do { id = try database.openMeeting(event) }
            catch { Self.meetingLogger.error("Opening an upcoming meeting failed: \(error.localizedDescription)") }
        }
        selectedID = id
    }
    public var plaudEnabled: Bool {
        didSet {
            guard plaudEnabled != oldValue else { return }
            preferences.plaudEnabled = plaudEnabled
            nextAttempt = plaudEnabled && automaticSync ? scheduledTick : nil
            if plaudEnabled {
                if busy || operation != nil {
                    pendingPlaudConnectionCheck = true
                } else {
                    launch { await self.checkPlaudConnection(manual: false) }
                }
            } else {
                cancelPlaudWork()
            }
        }
    }
    public var automaticSync: Bool {
        didSet {
            preferences.automaticSync = automaticSync
            nextAttempt = plaudEnabled && automaticSync ? scheduledTick : nil
        }
    }
    public private(set) var lastSync: Date?
    public private(set) var nextAttempt: Date?
    public private(set) var notesModel: NotesModel?
    let recordingSettings: RecordingSettings?
    private(set) var recordings: MeetingRecording?
    let recordingPanel = RecordingPanelController()
    private(set) var quitCoordinator: RecordingQuitCoordinator!
    public private(set) var updateRelaunchCoordinator: AppUpdateRelaunchCoordinator!
    public var isRecordingProtected: Bool { recordings?.isProtectedFromTermination ?? false }
    let microphoneApplications = MicrophoneApplicationSource()
    @ObservationIgnored private var recordingWork: Task<Void, Never>?
    @ObservationIgnored private var recordingActivation: AnyCancellable?
    deinit { recordingWork?.cancel() }

    enum RecordingDeletion: Equatable {
        case recording(UUID, linked: Bool)
        case reset
    }
    var pendingRecordingDeletion: RecordingDeletion?

    func confirmRecordingDeletion() async {
        guard let request = pendingRecordingDeletion, let recordings else { return }
        pendingRecordingDeletion = nil
        do {
            switch request {
            case .recording(let id, _):
                try await recordings.delete(id)
            case .reset:
                guard !busy else {
                    recordings.problem = plaudEnabled
                        ? "Wait for the PLAUD import to finish before resetting."
                        : "Wait for the current operation to finish before resetting."
                    return
                }
                busy = true
                defer {
                    busy = false
                    runPendingPlaudConnectionCheckIfNeeded()
                }
                try await recordings.resetMeetingData()
            }
        } catch MeetingRecording.DeletionError.cleanupPending {
            recordings.problem = MeetingRecording.cleanupWarning
        } catch {
            recordings.problem = request == .reset ? "Couldn’t reset meeting data." : "Couldn’t delete the recording."
        }
    }

    private struct RecordingRequest {
        let date: Date
        let meeting: CalendarMeeting?
        let callApp: String?
        var application: MicrophoneApplication?
        var continuing: MeetingRecording.StoppedCall?
    }

    private func wireRecordingCalendarContext() {
        recordings?.calendarContext = { [weak self] date in
            guard let self else { return AppDatabase.SplitCalendarContext() }
            let disabled = self.calendarModel?.preferences.disabledIDs ?? []
            let live = await self.meetingReconciler?.splitMeetings(around: date, timeZone: self.timeZone, disabledIDs: disabled)
            return AppDatabase.SplitCalendarContext(disabledCalendarIDs: disabled, liveEvents: live)
        }
    }

    private func connectRecordings(starting request: RecordingRequest? = nil) {
        guard recordingWork == nil else { return }
        let controller: MeetingRecording
        if let recordings {
            guard recordings.libraryUnavailable else { return }
            controller = recordings
        } else {
            guard let database, let recordingSettings else { return }
            controller = MeetingRecording(database: database, settings: recordingSettings,
                                          microphoneUpdates: { [microphoneApplications] in await microphoneApplications.updates() })
            controller.onStopStateChanged = { [weak self] in self?.recordingStopStateChanged() }
            controller.observeCallHints()
            recordings = controller
            wireRecordingCalendarContext()
            wireRecordingCloudSync()
        }
        recordingWork = Task { [weak self] in
            var pending = request
            await controller.run {
                if let pending { self?.record(pending) }
                pending = nil
                self?.cloudSyncRecordingStoreReady()
            }
            if pending != nil && controller.libraryUnavailable { controller.startFailed = true }
            self?.recordingWork = nil
        }
    }

    @ObservationIgnored private var newRecording: (note: UUID, tab: NoteTab)?

    func record(_ meeting: CalendarMeeting? = nil, callApp: String? = nil, application: MicrophoneApplication? = nil) {
        let manual = meeting == nil && callApp == nil && application == nil
        record(RecordingRequest(date: now(), meeting: meeting, callApp: callApp,
                                application: manual ? recordings?.manualApplication : application))
    }

    func continueRecording(_ id: UUID) {
        guard let stopped = recordings?.stoppedCall, stopped.id == id else { return }
        record(RecordingRequest(date: now(), meeting: nil, callApp: nil,
                                application: stopped.application, continuing: stopped))
    }

    private func record(_ request: RecordingRequest) {
        guard let recordings, recordings.canRequestRecording else { return }
        if recordings.libraryUnavailable {
            connectRecordings(starting: request)
            return
        }
        Task { await startRecording(request, using: recordings) }
    }

    private func startRecording(_ request: RecordingRequest, using recordings: MeetingRecording) async {
        if let stopped = request.continuing, stopped.id != recordings.stoppedCall?.id { return }
        let started = await recordings.start(at: request.date, callApp: request.callApp,
                                             application: request.application, continuing: request.continuing?.original) {
            // Continue uses the original note, even if a different event is now closer.
            if request.continuing != nil { return nil }
            if let meeting = request.meeting { return meeting }
            return await meetingReconciler?.recordingMeeting(at: request.date, timeZone: timeZone,
                disabledIDs: calendarModel?.preferences.disabledIDs ?? [])
        }
        guard let id = started, id == recordings.activeID, let note = recordings.activeNoteID else { return }
        newRecording = (note, .transcript)
        selectNewRecording()
    }

    var reminders: [CalendarEvent] {
        // The Recording page still applies when the library could not open.
        if (recordings?.settings ?? recordingSettings)?.preferences.meetingReminders == false { return [] }
        guard let calendarModel else { return [] }
        let events = calendarModel.reminders
        guard let recordings, recordings.activeID != nil else { return events }
        // While recording, the next meeting appears at its start, not a minute early.
        return events.filter { $0.meetingID != recordings.activeMeetingID && $0.start <= calendarModel.remindersCheckedAt }
    }

    /// The cross hides this meeting's plate for good.
    func dismissReminder(_ event: CalendarEvent) {
        calendarModel?.handledReminder(for: CalendarMeeting(event: event))
    }

    /// «Continue» lives in the «…» menu of the last stopped recording until another one starts.
    func continueMenuItem(for note: NoteFeedItem) -> DSGlassMenuItem? {
        guard let controller = recordings, let stopped = controller.stoppedCall,
              note.id == RecordingNote.id(stopped.original) else { return nil }
        var item = DSGlassMenuItem(id: "recording-continue", title: "Continue", icon: .objectMic) { [weak self] in
            self?.continueRecording(stopped.id)
        }
        item.enabled = controller.canRequestRecording
        return item
    }

    /// Detection keeps running for manual recordings; only the offer to record is optional.
    var callHints: [CallHint] {
        guard let recordings, recordings.settings.preferences.callDetection else { return [] }
        return recordings.callHints
    }

    var recordingTitle: String? {
        guard let id = recordings?.activeNoteID else { return nil }
        return storedCard(id)?.title ?? recordings?.initialTitle
    }

    // Bind a tap to both identities on the plate. A stale click must never
    // stop a capture that started after the user saw the button.
    func recordReminder(_ event: CalendarEvent, replacing activeID: UUID?) async {
        guard let recordings, recordings.activeID == activeID, !recordings.busy, !recordings.resetting,
              recordings.activeMeetingID != event.meetingID, let calendarModel,
              reminders.contains(event) else { return }
        let meeting = CalendarMeeting(event: event)
        calendarModel.handledReminder(for: meeting)
        var warning: String?
        if activeID != nil {
            guard let outcome = await recordings.stop(), outcome != .recording else { return }
            // A gap can make an otherwise completed Stop partial. Keep its
            // warning when the next capture clears the previous problem.
            if outcome == .partial { warning = recordings.problem }
        }
        let request = RecordingRequest(date: now(), meeting: meeting, callApp: nil)
        if recordings.libraryUnavailable { connectRecordings(starting: request) }
        else { await startRecording(request, using: recordings) }
        if let warning {
            recordings.problem = [warning, recordings.problem].compactMap { $0 }.joined(separator: " ")
        }
    }

    func openReminder(_ event: CalendarEvent) -> Bool {
        guard reminders.contains(event) else { return false }
        guard preparePanelNavigation() else { return true }
        newRecording = nil
        openUpcoming(event)
        return true
    }

    func openRecordingNotes() -> Bool {
        guard let recordings, !recordings.busy, let note = recordings.activeNoteID else { return false }
        guard preparePanelNavigation() else { return true }
        newRecording = (note, .notes)
        selectNewRecording()
        return true
    }

    private func preparePanelNavigation() -> Bool {
        closeSearch(restoringFocus: false)
        closeSettings()
        guard finishHeaderEditingForSearch() else { return false }
        spaces.promises?.dismissForRecordingNotes()
        closeDocument()
        closeNotePicker()
        transcriptJump = nil
        return true
    }

    // An observation from the intent write may still be in flight. Wait for
    // the linked card so a stale refresh cannot immediately deselect it.
    private func selectNewRecording() {
        guard let (note, tab) = newRecording, resolved.cardsByID[note] != nil else { return }
        newRecording = nil
        tabSelectionID = note
        selectedID = note
        selectedTab = tab
    }

    @ObservationIgnored private var database: AppDatabase?
    private let databaseOpener: (() throws -> AppDatabase)?
    public private(set) var timeZone: TimeZone
    public private(set) var displayTimeZone: TimeZone
    public private(set) var timeFormat: TimeFormat = .twentyFourHour
    @ObservationIgnored private var displayZoneIdentifier = ""
    @ObservationIgnored private var timeSettingsSubscription: AnyCancellable?
    private var summaryPromptTemplate = SummaryPresentation.defaultPrompt
    @ObservationIgnored private var summarySettingsSubscription: AnyCancellable?
    @ObservationIgnored private var cloudSync: CloudSyncService?
    @ObservationIgnored private var cloudSyncToggleSubscription: AnyCancellable?
    @ObservationIgnored private var cloudSyncWakeSubscription: AnyCancellable?
    @ObservationIgnored private var cloudSyncAccountSubscription: AnyCancellable?
    @ObservationIgnored private var cloudSyncActiveAccountHash: String?
    @ObservationIgnored private var cloudSyncSettings: GeneralSettingsModel?
    @ObservationIgnored private var cloudSyncConfiguration: CloudSyncConfiguration?
    @ObservationIgnored private var cloudSyncServiceFactory: ((CloudSyncConfiguration, AppDatabase, @escaping @Sendable () async -> MeetingStore?, @escaping @Sendable (CloudSyncStatus) -> Void, @escaping @Sendable (UUID) -> Void) -> CloudSyncService)?
    let source: any PlaudSource
    @ObservationIgnored private var importer: PlaudImporter?
    private let preferences: any FeedPreferences
    private let now: () -> Date
    @ObservationIgnored private var started = false
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private var pendingPlaudConnectionCheck = false
    @ObservationIgnored private var plaudGeneration: UInt64 = 0
    @ObservationIgnored private var plaudBusyGeneration: UInt64?
    @ObservationIgnored private var cancelActivePlaudWork: (() -> Void)?
    @ObservationIgnored private var scheduledTick: Date?
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private var transcriptObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observedTranscriptID: UUID?
    @ObservationIgnored private var summaryObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observedSummaryID: UUID?
    @ObservationIgnored private var recordingEditObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observedRecordingEditID: UUID?
    /// The open recording card's split and trims: its «…» edits and the Summary tab.
    private(set) var selectedRecordingEdits = RecordingEditState.none
    /// «Restore trimmed» over the window, from a card menu or a cut quote's link.
    var restoreTrimmed: RestoreTrimmedModel?
    /// «Trim or split» over the window.
    var trimEditor: TrimEditorModel?
    /// The engine's facts about the open recording, for its trim entries.
    var trimSource: (recording: UUID, state: TrimSourceState)?
    /// Undo split from the open second part: the feed loses that card before the edit returns.
    @ObservationIgnored var pendingSplitUndo: CardIDChange?
    /// «Undo split» is running; the toast says «Undoing…».
    @ObservationIgnored var undoingSplit = false
    @ObservationIgnored private var linksObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observedLinksID: UUID?
    @ObservationIgnored private var searchObservation: AnyDatabaseCancellable?

    /// The People store reads and writes the same database.
    var peopleDatabase: AppDatabase? { database }
    /// The Meetings feed starts on the first launch day; People counts follow it.
    var feedFirstLaunch: Date { preferences.firstLaunch }
    public convenience init() {
        self.init(databaseOpener: { try AppDatabase(url: ProcessInfo.processInfo.environment[AppIdentity.unitTestingEnvironmentKey] == "1" ? nil : AppDatabase.defaultURL) })
    }
    public convenience init(databaseOpener: @escaping () throws -> AppDatabase) {
        let preferences = DefaultsFeedPreferences()
        self.init(source: MCPPlaudSource(previouslySignedIn: preferences.hasConnected),
            databaseResult: Result(catching: databaseOpener), preferences: preferences, databaseOpener: databaseOpener)
    }
    public func respondToAgent(_ request: [String: Any], calendars: CalendarModel) async throws -> [String: Any] {
        guard let database else { throw CardReadError.invalid(databaseError ?? "\(AppIdentity.displayName) could not open its database. Open \(AppIdentity.displayName) and check its window.") }
        return try await AgentMeetingService(database: database, calendars: calendars).respond(request)
    }
    public convenience init(source: any PlaudSource, database: AppDatabase, preferences: any FeedPreferences,
                            timeZone: TimeZone = .autoupdatingCurrent, now: @escaping () -> Date = Date.init) {
        self.init(source: source, databaseResult: .success(database), preferences: preferences, timeZone: timeZone, now: now)
    }
    public func requestTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        quitCoordinator.requestTermination(reply: reply)
    }

    private func recordingStopStateChanged() {
        quitCoordinator.recordingStopStateChanged()
        updateRelaunchCoordinator.recordingProtectionChanged()
    }

    init(source: any PlaudSource, databaseResult: Result<AppDatabase, Error>, preferences: any FeedPreferences,
                 timeZone: TimeZone = .autoupdatingCurrent, now: @escaping () -> Date = Date.init,
                 databaseOpener: (() throws -> AppDatabase)? = nil, recordings: MeetingRecording? = nil,
                 recordingSettings: RecordingSettings? = nil,
                 includeLiveRecordingSettings: Bool = true,
                 defaults: UserDefaults = .standard,
                 faviconStore: FaviconStore = .shared,
                 disablesBackgroundWork: Bool = false,
                 quitPresenter: (any RecordingQuitPresenter)? = nil) {
        self.defaults = defaults
        self.faviconStore = faviconStore
        self.spaces = SpacesModel.app(settings: defaults)
        self.disablesBackgroundWork = disablesBackgroundWork
        self.recordings = recordings
        self.recordingSettings = recordingSettings ?? (includeLiveRecordingSettings ? RecordingSettings.live() : nil)
        self.databaseOpener = databaseOpener
        self.source = source; self.preferences = preferences; self.timeZone = timeZone; self.now = now; displayNow = now()
        displayTimeZone = timeZone
        database = try? databaseResult.get()
        notesModel = database.map { $0.notesModel }
        importer = database.map { PlaudImporter(source: source, database: $0) }
        // Read prior Plaud connection before a newly created database clears sync dates.
        let previouslyConnected = preferences.hasConnected || preferences.lastSync != nil || preferences.lastFullScan != nil
        if let stored = preferences.plaudEnabled {
            plaudEnabled = stored
        } else {
            plaudEnabled = previouslyConnected
            preferences.plaudEnabled = previouslyConnected
        }
        if database?.wasCreated == true { preferences.lastSync = nil; preferences.lastFullScan = nil }
        automaticSync = preferences.automaticSync; lastSync = preferences.lastSync
        if case .failure(let error) = databaseResult { databaseError = error.localizedDescription }
        // The last launch's Plaud failure and unreadable recordings stay visible,
        // except a stale not-connected error from a Mac where Plaud was never connected.
        hasConnectedPlaud = plaudPreviouslyConnected
        plaudFailure = preferences.plaudFailure
        clearStaleUnconnectedFailureIfNeeded()
        let stored = preferences.unreadableRecordings
        unreadableRecordings = stored.compactMap(\.recording).sorted { $0.start == $1.start ? $0.id < $1.id : $0.start > $1.start }
        unreadableReasons = Dictionary(stored.map { ($0.id, $0.error) }, uniquingKeysWith: { first, _ in first })
        recordingActivation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, self.recordings?.libraryUnavailable == true else { return }
                self.connectRecordings()
            }
        registerHeaderDrafts()
        rebuildImporter()
        let presenter = quitPresenter ?? RecordingQuitPanelController(mainWindow: { [recordingPanel] in recordingPanel.visibleMainWindow })
        quitCoordinator = RecordingQuitCoordinator(recordings: { [weak self] in self?.recordings }, presenter: presenter)
        updateRelaunchCoordinator = AppUpdateRelaunchCoordinator(isRecordingProtected: { [weak self] in self?.isRecordingProtected ?? false })
        recordings?.onStopStateChanged = { [weak self] in self?.recordingStopStateChanged() }
        wireRecordingCalendarContext()
        documentLinks = DocumentLinks { [weak self] id in self?.openDocumentLink(id) }
        startDatabaseObservation()
    }
    private func startDatabaseObservation() {
        // The first value of a (re)started observation is applied at once.
        lastFeedRefresh = 0; feedRefreshScheduled = false
        observation?.cancel()
        transcriptObservation?.cancel(); observedTranscriptID = nil
        summaryObservation?.cancel(); observedSummaryID = nil
        linksObservation?.cancel(); observedLinksID = nil
        documentsObservation?.cancel(); observedDocumentsID = nil
        recordingEditObservation?.cancel(); observedRecordingEditID = nil
        if let open = documentPage { observeOpenDocument(open.id) }
        observeDocumentLinks()
        attachSpaces()
        // The first value may come later (off the main thread): an opened database clears
        // the old open error now; a failing observation reports its own.
        if database == nil { feedLoaded = true } else { databaseError = nil }
        // Wait for the launch recovery attempt. If the library is unavailable, show
        // the last committed snapshot and keep the affected cards locked until retry.
        if !feedLoaded, let database, recordings != nil || recordingSettings != nil,
           recordings?.store == nil, recordings?.libraryUnavailable != true,
           (try? database.writer.read(AppDatabase.hasRecordingEdit)) == true {
            withObservationTracking {
                _ = recordings?.store
                _ = recordings?.libraryUnavailable
            } onChange: { [weak self] in
                Task { @MainActor in self?.startDatabaseObservation() }
            }
            return
        }
        observation = database?.observeResolvedMeetings(onError: { [weak self] error in
                self?.databaseError = error.localizedDescription
                self?.transcriptError = error.localizedDescription
                self?.summaryError = error.localizedDescription
                self?.linksError = error.localizedDescription
                self?.selectedLinks = []
                self?.linksObservation?.cancel(); self?.observedLinksID = nil
                self?.summaryObservation?.cancel(); self?.observedSummaryID = nil
                self?.recordingEditObservation?.cancel(); self?.observedRecordingEditID = nil
                self?.selectedRecordingEdits = .none
                self?.transcriptObservation?.cancel(); self?.observedTranscriptID = nil; self?.transcriptLoading = false
            }, onChange: { [weak self] resolved in
                guard let self else { return }
                if let id = self.selectedID, resolved.cardsByID[id] == nil,
                   self.resolved.snapshot.linkedCalendarPages.contains(id) || self.openCalendarPage != nil || self.notesModel?.cardID == id,
                   let meeting = resolved.snapshot.meetings.first(where: { $0.id == id }) {
                    self.openCalendarPage = resolved.snapshot.calendarCard(meeting)
                } else {
                    self.openCalendarPage = nil
                }
                self.resolved = resolved
                self.followCommittedMove()
                self.selectNewRecording()
                if !self.feedLoaded { self.feedLoaded = true }
                self.databaseError = nil
                self.scheduleFeedRefresh()
            })
    }
    /// A Plaud import commits one recording after another: deliveries closer than
    /// 150 ms share one feed rebuild (the first one, as at launch, runs at once).
    static let feedRefreshInterval: TimeInterval = 0.15
    @ObservationIgnored private var lastFeedRefresh: TimeInterval = 0
    @ObservationIgnored private var feedRefreshScheduled = false
    private func scheduleFeedRefresh() {
        // A card move (attach) or deletion of the open card is followed at once.
        if let selectedID, resolved.cardsByID[selectedID] == nil, calendarModel?.liveMeeting(selectedID) == nil {
            refreshFeed(now: displayNow, timeZone: timeZone); return
        }
        guard !feedRefreshScheduled else { return }
        let wait = Self.feedRefreshInterval - (ProcessInfo.processInfo.systemUptime - lastFeedRefresh)
        guard wait > 0 else { refreshFeed(now: displayNow, timeZone: timeZone); return }
        feedRefreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.feedRefreshScheduled else { return }
            self.refreshFeed(now: self.displayNow, timeZone: self.timeZone)
        }
    }
    public var canRetryDatabaseObservation: Bool { (database != nil || databaseOpener != nil) && (databaseError != nil || transcriptError != nil || summaryError != nil || linksError != nil) }
    /// Retry opening or observing the database without a timer or a Plaud connection.
    public func retryDatabaseObservation() {
        guard canRetryDatabaseObservation else { return }
        if database == nil, let databaseOpener {
            do {
                let opened = try databaseOpener()
                database = opened
                databaseSyncError = nil
                notesModel = opened.notesModel
                if runsInBackground { connectRecordings() }
                registerHeaderDrafts()
                rebuildImporter()
                if let calendarModel { configureMeetings(calendarModel, force: true) }
                if let cloudSyncSettings, let cloudSyncConfiguration {
                    configureCloudSync(cloudSyncSettings, configuration: cloudSyncConfiguration,
                                       serviceFactory: cloudSyncServiceFactory)
                }
                if opened.wasCreated {
                    preferences.lastSync = nil; preferences.lastFullScan = nil; lastSync = nil
                    hasConnectedPlaud = plaudPreviouslyConnected
                }
            } catch {
                databaseError = error.localizedDescription
                return
            }
        }
        startDatabaseObservation()
        if searchPresented { refreshSearch() }
    }
    public var noteCount: Int { notes.count }
    var topLayer: DSTopLayer {
        DSOpenDialogs.topLayer(searchPresented: searchPresented, settingsPresented: settingsPresented)
    }
    var isPageOnTop: Bool { topLayer == .page }
    /// The meeting page is in front: Rename and Copy transcript in the Edit menu apply.
    var meetingPageCommandsEnabled: Bool {
        selectedNote != nil && documentPage == nil && isPageOnTop
    }
    var selectedTranscriptCopy: TranscriptCopy { TranscriptCopy(transcript: selectedTranscript, error: transcriptError) }
    /// Settings › Storage: the database file, also when it failed to open; nil in memory.
    public var databaseLocation: URL? {
        if let database { return database.fileURL }
        return databaseOpener == nil ? nil : AppDatabase.defaultURL
    }
    public var selectedNote: NoteFeedItem? {
        // AppView reads this several times per body: a lookup, not a scan of the feed.
        guard let id = selectedID else { return nil }
        if let index = feedIndex[id] { return feedItems[index] }
        if let card = resolved.cardsByID[id] { return card }
        if let openCalendarPage { return openCalendarPage }
        return calendarModel?.liveMeeting(id).map { NoteFeedItem(recording: nil, meeting: $0) }
    }
    public var canSearch: Bool {
        let top = topLayer
        return top == .page || top == .search
    }
    public func setSettingsPresented(_ presented: Bool) {
        if presented { openSettings() } else { closeSettings() }
    }
    @discardableResult public func openSettings() -> Bool {
        guard !settingsPresented else { return true }
        guard finishHeaderEditingForSearch() else { return false }
        do { try notesModel?.flush() } catch { return false }
        for popover in DSOpenPopovers.open.reversed() { popover.dismiss() }
        let window = searchPresented ? searchWindow : NSApp?.keyWindow
        settingsWindow = window
        settingsResponder = searchPresented ? searchResponder : window?.firstResponder
        closeSearch(restoringFocus: false)
        DSOpenDialogs.suppressSheetFocusRestore()
        window?.makeFirstResponder(nil)
        settingsPresented = true
        return true
    }
    public func closeSettings() {
        guard settingsPresented else { return }
        settingsPresented = false
        restoreFocus(settingsResponder, in: settingsWindow)
        settingsResponder = nil; settingsWindow = nil
    }
    public func toggleSearch() {
        guard canSearch else { return }
        // Commands run inside AppKit menu dispatch. Mount the focused field only
        // after that action unwinds, so menu focus restoration cannot replace it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canSearch else { return }
            if self.searchPresented { self.closeSearch() } else { self.openSearch() }
        }
    }
    public func openSearch() {
        guard canSearch, !searchPresented, finishHeaderEditingForSearch() else { return }
        searchWindow = NSApp?.keyWindow
        searchResponder = searchWindow?.firstResponder
        searchNoteID = selectedID
        searchPresented = true
        refreshSearch()
    }
    public func closeSearch() { closeSearch(restoringFocus: true) }
    private func closeSearch(restoringFocus: Bool) {
        guard searchPresented else { return }
        searchPresented = false
        if restoringFocus, searchNoteID == selectedID { restoreFocus(searchResponder, in: searchWindow) }
        searchResponder = nil; searchWindow = nil; searchNoteID = nil
        searchObservation?.cancel(); searchObservation = nil
        searchDebounceTask?.cancel(); searchDebounceTask = nil
        searchEnterTask?.cancel(); searchEnterTask = nil
        searchResults = []; searchHighlight.set(nil); searchPending = false; searchError = nil
        searchScrollRequest = nil
    }
    private func restoreFocus(_ responder: NSResponder?, in window: NSWindow?) {
        DispatchQueue.main.async { [weak self, weak responder, weak window] in
            guard let self, self.isPageOnTop,
                  let window, window.isVisible, let view = responder as? NSView, view.window === window else { return }
            window.makeFirstResponder(view)
        }
    }
    public func clearSearch() { searchQuery = "" }
    public func refreshSearch() {
        searchObservation?.cancel(); searchObservation = nil
        searchDebounceTask?.cancel(); searchDebounceTask = nil
        searchEnterTask?.cancel(); searchEnterTask = nil
        searchError = nil
        searchScrollRequest = nil
        guard searchPresented, !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchResults = []; searchHighlight.set(nil); searchPending = false
            return
        }
        searchPending = true
        guard database != nil else { searchError = databaseError; searchPending = false; return }
        // The previous results stay visible (pending) until the pause ends.
        let query = searchQuery
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDebounce)
            guard !Task.isCancelled, let self, self.searchPresented, self.searchQuery == query else { return }
            self.searchDebounceTask = nil
            self.observeSearch(query)
        }
    }
    /// Enter while the pause runs (or before the first value lands): search now, off the
    /// main thread, show the results with the first highlighted, keep observing
    /// them and open the result. A query edit or a closed overlay meanwhile drops it.
    private func finishPendingSearch(thenOpen id: UUID?) {
        let query = searchQuery
        guard let database, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        searchDebounceTask?.cancel(); searchDebounceTask = nil
        searchEnterTask?.cancel()
        searchEnterTask = Task { [weak self] in
            let outcome: Result<[NoteSearchResult], Error>
            do { outcome = .success(try await database.appSearchResults(query)) } catch { outcome = .failure(error) }
            guard !Task.isCancelled, let self, self.searchPresented, self.searchQuery == query else { return }
            self.searchEnterTask = nil
            switch outcome {
            case .success(let results):
                self.searchResults = results; self.searchError = nil; self.searchPending = false
                if !results.contains(where: { $0.id == self.highlightedSearchID }) { self.searchHighlight.set(results.first?.id) }
            case .failure(let error):
                self.searchError = error.localizedDescription; self.searchPending = false
                return
            }
            if self.searchObservation == nil { self.observeSearch(query) }
            self.openLoadedSearchResult(id)
        }
    }
    private func observeSearch(_ query: String) {
        searchObservation = database?.observeSearch(query, onError: { [weak self] error in
            guard let self, self.searchPresented, self.searchQuery == query else { return }
            self.searchError = error.localizedDescription
            self.searchPending = false
        }, onChange: { [weak self] results in
            guard let self, self.searchPresented, self.searchQuery == query else { return }
            self.searchResults = results; self.searchError = nil
            self.searchPending = false
            if !results.contains(where: { $0.id == self.highlightedSearchID }) {
                self.searchHighlight.set(results.first?.id)
            }
        })
    }
    public func highlightSearchResult(_ id: UUID) {
        if searchResults.contains(where: { $0.id == id }) { searchHighlight.set(id) }
    }
    public func moveSearchHighlight(_ offset: Int) {
        guard !searchResults.isEmpty else { return }
        let index = searchResults.firstIndex { $0.id == highlightedSearchID } ?? 0
        let id = searchResults[min(max(index + offset, 0), searchResults.count - 1)].id
        searchHighlight.set(id)
        searchScrollRequest = SearchScrollRequest(noteID: id)
    }
    public func openSearchResult(_ id: UUID? = nil) {
        if searchPresented, searchPending { finishPendingSearch(thenOpen: id); return }
        openLoadedSearchResult(id)
    }
    private func openLoadedSearchResult(_ id: UUID?) {
        guard searchPresented, !searchPending, searchError == nil,
              let id = id ?? highlightedSearchID, searchResults.contains(where: { $0.id == id }) else { return }
        selectedID = id
        closeSearch()
    }
    public func searchDay(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = displayTimeZone
        return calendar.isDate(date, inSameDayAs: displayNow) ? "Today" : formatted(date, "EEE, MMM d")
    }
    private static func group(_ notes: [NoteFeedItem], timeZone: TimeZone) -> [NoteDay] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let grouped = Dictionary(grouping: notes) { calendar.startOfDay(for: $0.date) }
        return grouped.keys.sorted(by: >).map { NoteDay(date: $0, notes: grouped[$0, default: []].sorted { $0.date > $1.date }) }
    }

    /// The app session starts the timers with the app, before any window, and they
    /// run until Since quits: a closed window keeps Plaud sync, calendar reconcile and
    /// Calendar's own refreshes going. Views and tests without a session call `run()`.
    public func startBackgroundWork(calendars: CalendarModel, general: GeneralSettingsModel,
                                    cloudSyncConfiguration: CloudSyncConfiguration? = nil) {
        guard !disablesBackgroundWork, backgroundWork == nil else { return }
        connectRecordings()
        configureTimeSettings(general)
        configureSummarySettings(general)
        configureCloudSync(general, configuration: cloudSyncConfiguration)
        calendars.configureTimeSettings(general)
        configureMeetings(calendars)
        backgroundWork = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await calendars.run() }
                group.addTask { await self?.runTimers() }
            }
        }
    }
    /// Wires time and summary settings without starting recordings, Plaud sync, or calendar timers.
    func configureStaticSession(calendars: CalendarModel, general: GeneralSettingsModel) {
        configureTimeSettings(general)
        configureSummarySettings(general)
        calendars.configureTimeSettings(general)
    }
    /// The app session owns the timers (see `startBackgroundWork`).
    public var runsInBackground: Bool { backgroundWork != nil || disablesBackgroundWork }
    @ObservationIgnored private let disablesBackgroundWork: Bool
    @ObservationIgnored var backgroundWork: Task<Void, Never>?
    /// A view without an app session (previews, tests) owns both timers while it lives.
    public func run() async {
        guard !disablesBackgroundWork, backgroundWork == nil else { return }
        await runTimers()
    }
    /// Calendar work does not depend on Plaud authentication or its switch.
    private func runTimers() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(Self.syncInterval)) } catch { break }
                    // A Plaud sync on its own timer ends with a reconcile: skip a second pass.
                    guard let self else { break }
                    if let last = await self.lastReconcileStart, Date().timeIntervalSince(last) < Self.syncInterval / 2 { continue }
                    await self.reconcileMeetings()
                }
            }
            await start()
            while !Task.isCancelled {
                scheduleNextTick()
                do { try await Task.sleep(for: .seconds(Self.syncInterval)) } catch { break }
                await timerFired()
            }
            group.cancelAll()
        }
    }

    public func start() async {
        guard !started else { return }
        started = true
        await placeSpacesHistory()
        await reconcileMeetings(startup: true)
        guard plaudEnabled else { return }
        await checkPlaudConnection(manual: false)
    }
    public func timerFired() async {
        scheduleNextTick()
        if plaudEnabled && automaticSync { await sync(manual: false) }
    }
    private func scheduleNextTick() {
        scheduledTick = now().addingTimeInterval(Self.syncInterval)
        nextAttempt = plaudEnabled && automaticSync ? scheduledTick : nil
    }
    public func syncNow() {
        guard plaudEnabled else { return }
        launch { await self.sync(manual: true) }
    }
    public func signIn() {
        guard plaudEnabled else { return }
        launch { await self.connect() }
    }
    public func checkConnection() {
        guard plaudEnabled else { return }
        launch { await self.recheckConnection() }
    }
    public func importPeriod(from: Date, through: Date) {
        guard plaudEnabled else { return }
        launch { await self.performImport(from: from, through: through) }
    }
    public func cancelImport() {
        if progress != nil {
            operation?.cancel()
            cancelActivePlaudWork?()
        }
    }
    private func launch(_ action: @escaping @MainActor () async -> Void) {
        guard !busy, operation == nil else { return }
        let generation = plaudGeneration
        operation = Task {
            await action()
            if self.plaudGeneration == generation { self.operation = nil }
        }
    }
    private func runPendingPlaudConnectionCheckIfNeeded() {
        guard pendingPlaudConnectionCheck, plaudEnabled, !busy, operation == nil else { return }
        pendingPlaudConnectionCheck = false
        launch { await self.checkPlaudConnection(manual: false) }
    }
    private func cancelPlaudWork() {
        plaudGeneration &+= 1
        pendingPlaudConnectionCheck = false
        operation?.cancel()
        operation = nil
        cancelActivePlaudWork?()
        cancelActivePlaudWork = nil
        signInSetupError = nil
        if plaudBusyGeneration != nil {
            plaudBusyGeneration = nil
            busy = false
            progress = nil
            rebuildImporter()
        }
    }
    private func awaitPlaud<T: Sendable>(
        generation: UInt64,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard plaudEnabled, plaudGeneration == generation else { throw CancellationError() }
        let task = Task { try await work() }
        cancelActivePlaudWork = { task.cancel() }
        defer {
            if plaudGeneration == generation { cancelActivePlaudWork = nil }
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard plaudEnabled, plaudGeneration == generation else { throw CancellationError() }
        return try result.get()
    }
    public func recheckConnection() async {
        guard plaudEnabled, !busy else { return }
        await checkPlaudConnection(manual: true)
    }
    private func checkPlaudConnection(manual: Bool) async {
        guard plaudEnabled, !busy else { return }
        let generation = plaudGeneration
        busy = true; plaudBusyGeneration = generation; signInSetupError = nil
        let signedIn = await inspectPlaudConnection(generation: generation)
        if plaudBusyGeneration == generation {
            plaudBusyGeneration = nil
            busy = false
        }
        guard signedIn, plaudEnabled, plaudGeneration == generation else { return }
        await sync(manual: manual)
    }
    private func inspectPlaudConnection(generation: UInt64) async -> Bool {
        guard plaudEnabled, plaudGeneration == generation else { return false }
        do {
            let source = self.source
            let auth = try await awaitPlaud(generation: generation) { try await source.authentication() }
            guard plaudEnabled, plaudGeneration == generation else { return false }
            plaudToolIssue = nil
            authentication = auth
            switch auth {
            case .signedIn:
                markPlaudConnected()
                return true
            case .expired:
                present(PlaudError.authenticationExpired)
                return false
            case .notSignedIn:
                if plaudPreviouslyConnected {
                    present(PlaudError.notSignedIn)
                } else {
                    clearStaleUnconnectedFailureIfNeeded()
                }
                return false
            }
        } catch is CancellationError {
            return false
        } catch {
            guard plaudEnabled, plaudGeneration == generation else { return false }
            present(error)
            return false
        }
    }
    public func connect() async {
        guard plaudEnabled, !busy else { return }
        let generation = plaudGeneration
        busy = true; plaudBusyGeneration = generation; signInSetupError = nil
        var shouldSync = false
        do {
            let source = self.source
            try await awaitPlaud(generation: generation) { try await source.signIn() }
            guard plaudEnabled, plaudGeneration == generation else { return }
            plaudToolIssue = nil
            let auth = try await awaitPlaud(generation: generation) { try await source.authentication() }
            guard plaudEnabled, plaudGeneration == generation else { return }
            authentication = auth
            if auth == .signedIn {
                markPlaudConnected()
                recordPlaud(nil)
                shouldSync = true
            }
        } catch is CancellationError {
        } catch {
            if plaudEnabled, plaudGeneration == generation {
                present(error, duringSignIn: true)
            }
        }
        if plaudBusyGeneration == generation {
            plaudBusyGeneration = nil
            busy = false
        }
        guard shouldSync, plaudEnabled, plaudGeneration == generation else { return }
        await sync(manual: true)
    }
    public func sync(manual: Bool) async {
        guard plaudEnabled, !busy else { return }
        retryDatabaseObservation()
        guard let importer else { databaseSyncError = databaseError; return }
        let generation = plaudGeneration
        databaseSyncError = nil; signInSetupError = nil
        busy = true; plaudBusyGeneration = generation
        defer {
            if plaudBusyGeneration == generation {
                plaudBusyGeneration = nil
                busy = false
            }
        }
        if scheduledTick == nil { scheduleNextTick() }
        let policy = SyncPolicy(firstLaunch: preferences.firstLaunch,
            lastSync: preferences.lastSync, lastFullScan: preferences.lastFullScan)
        let syncNow = now()
        do {
            let result = try await awaitPlaud(generation: generation) {
                try await importer.sync(policy: policy, now: syncNow, manual: manual)
            }
            guard plaudEnabled, plaudGeneration == generation else { return }
            preferences.lastSync = result.completedAt; lastSync = result.completedAt
            if result.fullScan { preferences.lastFullScan = result.completedAt }
            plaudToolIssue = nil
            authentication = .signedIn; markPlaudConnected()
            recordPlaud(nil)
        } catch is CancellationError {
            guard plaudEnabled, plaudGeneration == generation else { return }
        } catch {
            guard plaudEnabled, plaudGeneration == generation else { return }
            await presentImportError(error, importer: importer, generation: generation)
        }
        guard plaudEnabled, plaudGeneration == generation else { return }
        await keepUnreadable(importer, generation: generation)
        guard plaudEnabled, plaudGeneration == generation else { return }
        await reconcileMeetings()
    }
    public func performImport(from: Date, through: Date) async {
        guard plaudEnabled, !busy else { return }
        retryDatabaseObservation()
        guard let importer else { databaseSyncError = databaseError; return }
        let generation = plaudGeneration
        importDateRange = ImportDateRange(from: from, through: through)
        databaseSyncError = nil; signInSetupError = nil
        busy = true; plaudBusyGeneration = generation
        progress = ImportProgress(completed: 0, total: 0); importMessage = nil
        defer {
            if plaudBusyGeneration == generation {
                plaudBusyGeneration = nil
                busy = false
                progress = nil
            }
        }
        let zone = timeZone
        let importNow = now()
        do {
            try await awaitPlaud(generation: generation) { [weak self] in
                try await importer.importPeriod(from: from, through: through, timeZone: zone, now: importNow,
                    progress: { [weak self] value in await self?.setProgress(value, generation: generation) })
            }
            guard plaudEnabled, plaudGeneration == generation else { return }
            plaudToolIssue = nil
            authentication = .signedIn; markPlaudConnected()
            recordPlaud(nil)
            let count = Set(await importer.failures.filter { ($0.error as? PlaudError)?.isRecordingScoped == true }.map(\.recordingID)).count
            guard plaudEnabled, plaudGeneration == generation else { return }
            if count == 0 { importMessage = "Import complete" }
            else if count == 1 { importMessage = "Import complete. 1 recording couldn't be loaded." }
            else { importMessage = "Import complete. \(count) recordings couldn't be loaded." }
        } catch is CancellationError {
            guard plaudEnabled, plaudGeneration == generation else { return }
            importMessage = "Import cancelled. Saved meetings are kept."
        } catch PlaudError.cancelled {
            guard plaudEnabled, plaudGeneration == generation else { return }
            importMessage = "Import cancelled. Saved meetings are kept."
        } catch {
            guard plaudEnabled, plaudGeneration == generation else { return }
            await presentImportError(error, importer: importer, generation: generation)
        }
        guard plaudEnabled, plaudGeneration == generation else { return }
        await keepUnreadable(importer, generation: generation)
        guard plaudEnabled, plaudGeneration == generation else { return }
        await reconcileMeetings()
    }
    /// Settings › Integrations lists these again after a relaunch.
    private func keepUnreadable(_ importer: PlaudImporter, generation: UInt64) async {
        let recordings = await importer.unreadableRecordings
        let reasons = await importer.unreadableReasons
        let stored = await importer.storedUnreadable
        guard plaudEnabled, plaudGeneration == generation else { return }
        unreadableRecordings = recordings
        unreadableReasons = reasons
        preferences.unreadableRecordings = stored
    }
    private var plaudPreviouslyConnected: Bool {
        preferences.hasConnected || preferences.lastSync != nil || preferences.lastFullScan != nil
    }
    private func markPlaudConnected() {
        preferences.hasConnected = true
        hasConnectedPlaud = true
    }
    /// The last Plaud failure (nil: a success) for Settings and the sidebar hint, across launches.
    private func recordPlaud(_ message: String?) {
        let failure = message.map { SyncFailure(message: $0, date: now()) }
        plaudFailure = failure; preferences.plaudFailure = failure
    }
    private func clearStaleUnconnectedFailureIfNeeded() {
        guard !plaudPreviouslyConnected,
              let failure = plaudFailure ?? preferences.plaudFailure,
              PlaudError.isUnconnectedFailureMessage(failure.message) else { return }
        plaudFailure = nil
        preferences.plaudFailure = nil
    }
    func setProgress(_ value: ImportProgress, generation: UInt64? = nil) {
        if let generation, (!plaudEnabled || plaudGeneration != generation) { return }
        progress = value
    }
    private func presentImportError(_ error: Error, importer: PlaudImporter, generation: UInt64) async {
        guard plaudEnabled, plaudGeneration == generation else { return }
        if error as? PlaudError == .rateLimited { present(error); return }
        let failures = await importer.failures
        guard plaudEnabled, plaudGeneration == generation else { return }
        let authenticationError = failures.first {
            $0.error as? PlaudError == .notSignedIn || $0.error as? PlaudError == .authenticationExpired
        }?.error
        present(authenticationError ?? error)
    }
    private func present(_ error: Error, duringSignIn: Bool = false) {
        if let plaudError = error as? PlaudError {
            plaudToolIssue = plaudError.isToolSetupError ? plaudError : nil
        }
        if !plaudPreviouslyConnected, let plaudError = error as? PlaudError, plaudError.isUnconnectedSetupError {
            authentication = .notSignedIn
            clearStaleUnconnectedFailureIfNeeded()
            signInSetupError = duringSignIn ? error.localizedDescription : nil
            return
        }
        if error as? PlaudError == .authenticationExpired { authentication = .expired }
        if error as? PlaudError == .notSignedIn { authentication = plaudPreviouslyConnected ? .expired : .notSignedIn }
        signInSetupError = nil
        recordPlaud(error.localizedDescription)
    }
    private func updateSelection() {
        updateSummarySelection()
        updateRecordingEditSelection()
        updateLinksSelection()
        updateDocumentsSelection()
        guard databaseError == nil, let note = selectedNote else {
            transcriptObservation?.cancel(); observedTranscriptID = nil
            setTranscript(.processing); transcriptError = databaseError
            return
        }
        guard let id = note.recording?.id else {
            transcriptObservation?.cancel(); observedTranscriptID = nil
            setTranscript(.noRecording); transcriptError = nil
            return
        }
        guard observedTranscriptID != id else { return }
        transcriptObservation?.cancel(); observedTranscriptID = id
        setTranscript(.processing); transcriptError = nil
        transcriptLoading = true
        transcriptObservation = database?.observePreparedTranscript(for: id, onError: { [weak self] error in
            guard let self, self.observedTranscriptID == id else { return }
            self.transcriptError = error.localizedDescription; self.transcriptLoading = false
        }, onChange: { [weak self] prepared in
            // The selection may have followed a meeting onto this recording meanwhile.
            guard let self, self.observedTranscriptID == id else { return }
            self.setTranscript(prepared.transcript, utterances: prepared.utterances); self.transcriptError = nil
        })
    }
    private func updateSummarySelection() {
        // A committed card move already gave us its destination and tab, even
        // when the background feed has not delivered the new recording yet.
        let note = selectedNote
        guard databaseError == nil, let id = selectedID, note != nil || tabSelectionID == id else {
            summaryObservation?.cancel(); observedSummaryID = nil
            selectedSummary = nil; summaryError = databaseError
            return
        }
        guard observedSummaryID != id else { return }
        summaryObservation?.cancel(); observedSummaryID = id
        summaryError = nil
        summaryObservation = database?.observeSummary(for: id, followMeeting: note?.meeting?.id == id, onError: { [weak self] error in
            guard let self, self.selectedID == id else { return }
            self.summaryError = error.localizedDescription
            if self.tabSelectionID != id { self.selectedTab = .transcript; self.tabSelectionID = id }
        }, onChange: { [weak self] summary in
            guard let self, self.selectedID == id else { return }
            self.selectedSummary = summary; self.summaryError = nil
            if self.tabSelectionID != id, let note {
                self.tabSelectionID = id
                self.selectedTab = NoteTab.initial(for: note, summary: summary, now: self.now())
            }
        })
    }
    private func updateRecordingEditSelection() {
        guard databaseError == nil, let recording = selectedNote?.recording?.recordingID else {
            recordingEditObservation?.cancel(); observedRecordingEditID = nil
            selectedRecordingEdits = .none
            return
        }
        guard observedRecordingEditID != recording else { return }
        recordingEditObservation?.cancel(); observedRecordingEditID = recording
        selectedRecordingEdits = .none
        recordingEditObservation = database?.observeRecordingEditState(for: recording, onError: { [weak self] _ in
            guard let self, self.observedRecordingEditID == recording else { return }
            self.selectedRecordingEdits = .none
        }, onChange: { [weak self] state in
            guard let self, self.observedRecordingEditID == recording else { return }
            self.selectedRecordingEdits = state
        })
    }
    private func updateLinksSelection() {
        guard databaseError == nil, let note = selectedNote else {
            linksObservation?.cancel(); observedLinksID = nil
            selectedLinks = []; linksError = databaseError
            return
        }
        let id = note.id
        guard observedLinksID != id else { return }
        linksObservation?.cancel(); observedLinksID = id
        selectedLinks = []; linksError = nil
        linksObservation = database?.observeLinks(for: id, onError: { [weak self] _ in
            guard let self, self.selectedID == id else { return }
            self.linksError = "Could not load links. Try again."
        }, onChange: { [weak self] links in
            guard let self, self.selectedID == id else { return }
            self.selectedLinks = links; self.linksError = nil
        })
    }
    func saveLink(cardID: UUID, id: UUID?, url: String, title: String) async throws {
        guard let database else { throw CocoaError(.fileReadUnknown) }
        if let id { _ = try await database.updateLink(id: id, url: url, title: title) }
        else { _ = try await database.addLink(to: writeTarget(cardID), url: url, title: title, timeZone: timeZone) }
    }
    func deleteLink(id: UUID) async throws {
        guard let database else { throw CocoaError(.fileReadUnknown) }
        let restore = try database.deleteLinkRestorably(id)
        recordLinkDeletionUndo(id: id, restore: restore)
    }
    private func recordLinkDeletionUndo(id: UUID, restore: @escaping UndoRestore) {
        undo.record("Link removed", name: "Remove Link") { [weak self] in
            guard let self else { return }
            do { try restore() } catch { return }
            self.undo.record("Link removed", name: "Remove Link") { [weak self] in
                guard let self, let database = self.database,
                      let redoRestore = try? database.deleteLinkRestorably(id) else { return }
                self.recordLinkDeletionUndo(id: id, restore: redoRestore)
            }
        }
    }
    public func summarySignature(_ summary: NoteSummary) -> String {
        guard let date = summary.writtenDate else { return "Written by your agent via MCP · " + summary.writtenAt }
        return "Written by your agent via MCP · " + formatted(date,
            SummaryPresentation.dateFormat(writtenAt: date, now: now(), timeZone: displayTimeZone))
    }
    public func summaryPrompt(for note: NoteFeedItem) -> String {
        SummaryPresentation.prompt(title: note.title, date: formatted(note.date, "yyyy-MM-dd"), id: note.id, template: summaryPromptTemplate)
    }
    private func rebuildImporter() {
        importer = database.map { database in
            PlaudImporter(source: source, database: database, restored: preferences.unreadableRecordings, matchRecording: { [weak self] recording in
                await self?.matchImportedRecording(recording)
            })
        }
    }
    public func configureTimeSettings(_ settings: GeneralSettingsModel) {
        timeSettingsSubscription = settings.$timeFormat.combineLatest(settings.$timeZoneIdentifier).sink { [weak self] format, identifier in
            guard let self else { return }
            self.timeFormat = format
            self.displayZoneIdentifier = identifier
            self.refreshFeed(now: self.displayNow, timeZone: self.timeZone)
        }
    }
    public func configureSummarySettings(_ settings: GeneralSettingsModel) {
        summarySettingsSubscription = settings.$summaryPrompt.sink { [weak self] in self?.summaryPromptTemplate = $0 }
    }
    public func configureCloudSync(_ settings: GeneralSettingsModel, configuration: CloudSyncConfiguration?) {
        configureCloudSync(settings, configuration: configuration, serviceFactory: nil)
    }
    func configureCloudSync(
        _ settings: GeneralSettingsModel,
        configuration: CloudSyncConfiguration?,
        serviceFactory: ((CloudSyncConfiguration, AppDatabase, @escaping @Sendable () async -> MeetingStore?, @escaping @Sendable (CloudSyncStatus) -> Void, @escaping @Sendable (UUID) -> Void) -> CloudSyncService)?
    ) {
        cloudSyncSettings = settings
        cloudSyncConfiguration = configuration
        cloudSyncServiceFactory = serviceFactory
        cloudSyncToggleSubscription = nil
        cloudSyncWakeSubscription = nil
        cloudSyncAccountSubscription = nil
        cloudSyncActiveAccountHash = nil
        guard let configuration, let database, settings.iCloudSyncAvailable else {
            if let existing = cloudSync {
                cloudSync = nil
                Task { await existing.setEnabled(false) }
            }
            wireRecordingCloudSync()
            return
        }
        let storeProvider: @Sendable () async -> MeetingStore? = { [weak self] in
            await self?.currentRecordingStore()
        }
        let statusHandler: @Sendable (CloudSyncStatus) -> Void = { [weak self, weak settings] status in
            Task { @MainActor in
                self?.cloudSyncActiveAccountHash = status.activeAccountHash
                if status.disabledByRemoteDeletion {
                    settings?.disableICloudSync(reason: status.waitReason ?? CloudSyncStatus.cloudDataDeletedMessage)
                } else {
                    settings?.iCloudSyncWaitReason = status.waitReason
                }
            }
        }
        let importedHandler: @Sendable (UUID) -> Void = { [weak self] noteID in
            Task { @MainActor in self?.cloudSyncDidImport(noteID: noteID) }
        }
        let service = serviceFactory?(configuration, database, storeProvider, statusHandler, importedHandler)
            ?? CloudSyncService.live(
                containerIdentifier: configuration.containerIdentifier,
                database: database,
                recordingStore: storeProvider,
                onStatusChange: statusHandler,
                onMeetingImported: importedHandler
            )
        cloudSync = service
        wireRecordingCloudSync()
        if recordings?.activeID != nil {
            Task { await service.setRecordingActive(true) }
        }
        if recordings?.scheduler?.isProcessing == true {
            Task { await service.setProcessingActive(true) }
        }
        var isFirstEmission = true
        cloudSyncToggleSubscription = settings.$iCloudSyncEnabled.sink { [weak self] enabled in
            let trigger: CloudSyncTrigger = isFirstEmission ? .startup : .toggleOn
            isFirstEmission = false
            if !enabled {
                self?.cloudSyncActiveAccountHash = nil
            }
            Task { await service.setEnabled(enabled, trigger: trigger) }
        }
        cloudSyncWakeSubscription = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { _ in
                Task { await service.systemDidWake() }
            }
        cloudSyncAccountSubscription = NotificationCenter.default
            .publisher(for: .CKAccountChanged)
            .sink { _ in
                Task { await service.accountStatusDidChange() }
            }
    }
    private func wireRecordingCloudSync() {
        recordings?.isSyncEnabled = { [weak self] in
            guard let self, let settings = self.cloudSyncSettings, self.cloudSync != nil else { return false }
            return settings.iCloudSyncAvailable && settings.iCloudSyncEnabled
        }
        recordings?.syncAccountHash = { [weak self] in
            self?.cloudSyncActiveAccountHash
        }
        recordings?.onRecordingReady = { [weak self] noteID in
            guard let service = self?.cloudSync else { return }
            Task { await service.recordingBecameReady(noteID: noteID) }
        }
        recordings?.onRecordingActiveChanged = { [weak self] active in
            guard let service = await self?.cloudSync else { return }
            await service.setRecordingActive(active)
        }
        recordings?.onProcessingActiveChanged = { [weak self] active in
            guard let service = await self?.cloudSync else { return }
            await service.setProcessingActive(active)
        }
        recordings?.ensureAudioAvailable = { [weak self] recordingID, channel in
            guard let service = await self?.cloudSync else {
                throw MeetingAudioError.audioNotDownloaded
            }
            try await service.downloadAudioOnDemand(recordingID: recordingID, channel: channel)
        }
        if let service = cloudSync {
            database?.setSyncDirtyNotifier { [weak service] in
                guard let service else { return }
                Task { await service.localMeetingsChanged() }
            }
            database?.notesModel.onTypingActivity = { [weak service] in
                guard let service else { return }
                Task { await service.recordTypingActivity() }
            }
        } else {
            database?.setSyncDirtyNotifier(nil)
            database?.notesModel.onTypingActivity = nil
        }
    }
    private func currentRecordingStore() -> MeetingStore? {
        recordings?.store
    }
    private func cloudSyncRecordingStoreReady() {
        guard let service = cloudSync else { return }
        Task { await service.recordingStoreReady() }
    }
    private func cloudSyncDidImport(noteID: UUID) {
        guard let note = try? database?.note(noteID),
              let recordingID = RecordingNote.recordingID(note.plaudID) else { return }
        recordings?.bumpTranscriptVersion(for: recordingID)
    }
    public func configureMeetings(_ calendars: CalendarModel, force: Bool = false) {
        guard force || calendarModel !== calendars else { return }
        calendarModel = calendars
        recordings?.onMeetingStarted = { [weak calendars] in calendars?.handledReminder(for: $0) }
        meetingReconciler = database.map { MeetingReconciler(source: calendars.source, database: $0) }
        wireRecordingCalendarContext()
        calendars.onClockChange = { [weak self] date, zone in self?.refreshFeed(now: date, timeZone: zone) }
        calendars.retryReconcile = { [weak self] in await self?.reconcileMeetings() }
        calendars.onSourceChange = { [weak self] in
            await self?.reconcileMeetings()
            await self?.refreshMeetingPicker()
        }
        refreshFeed(now: calendars.displayNow, timeZone: calendars.timeZone)
    }
    public func refreshFeed(now date: Date, timeZone zone: TimeZone) {
        displayNow = date
        timeZone = zone
        let display = TimeZone(identifier: displayZoneIdentifier) ?? zone
        if display != displayTimeZone { displayTimeZone = display } // @Published: no republish on the minute tick
        // Every refresh (any write, the minute tick) used to drop the formatter cache;
        // its key already holds the format and zone, so a change makes new entries.
        feedRefreshScheduled = false; lastFeedRefresh = ProcessInfo.processInfo.systemUptime
        // Recordings and the feed built from them change together.
        if notes != resolved.snapshot.notes { notes = resolved.snapshot.notes }
        // An opened calendar card may have been replaced in the snapshot
        // before its first feed refresh. Its own id is still the meeting id.
        let previousMeetingID = selectedNote?.meeting?.id ?? selectedID
        feedItems = MeetingRules.feed(cards: resolved.cards, disabledIDs: calendarModel?.preferences.disabledIDs ?? [],
            firstLaunch: preferences.firstLaunch, now: date, timeZone: zone)
        // The minute tick and unrelated writes usually leave the feed as it was:
        // republishing would re-render Home and every visible row for nothing.
        // Day labels («Today») and row times also follow the display day and zone.
        let grouped = Self.group(feedItems, timeZone: displayTimeZone)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = displayTimeZone
        let presentation = FeedPresentation(zone: displayTimeZone.identifier, day: calendar.startOfDay(for: date))
        if grouped != days || presentation != feedPresentation { days = grouped; feedPresentation = presentation }
        feedState.update(days: days, presentation: presentation, timeFormat: timeFormat)
        attachSpaces()
        refreshInboxCount()
        // A stored card stays selected outside the feed too (an opened upcoming
        // meeting, a search result from a disabled calendar).
        if let selectedID, resolved.cardsByID[selectedID] == nil, openCalendarPage == nil,
           calendarModel?.liveMeeting(selectedID) == nil {
            if let merge = pendingSplitUndo, merge.from == selectedID, resolved.cardsByID[merge.to] != nil {
                // Its notes, links and documents went to the first part in the same transaction.
                followDocumentContext(to: merge.to)
            } else if let previousMeetingID, let replacement = feedItems.first(where: { $0.meeting?.id == previousMeetingID && $0.recording != nil }) {
                // changeCards moved the summary in the same transaction. Keep the
                // user's tab while following the meeting onto its recording id.
                followHeader(from: selectedID, to: replacement.id)
                tabSelectionID = replacement.id
                followDocumentContext(to: replacement.id)
            } else if let fallback = remainingDocumentContext(excluding: selectedID) {
                followDocumentContext(to: fallback)
            } else { self.selectedID = nil }
        }
        calendarModel?.updateCardTitles(resolved.titlesByMeeting)
        updateSelection()
    }
    /// Schema v20 left existing history in the Inbox; automatic placement runs once, off the main thread.
    /// Cards no rule places stay in the Inbox; a failed pass runs again at the next launch.
    /// The database records that it had the pass (a new database starts with it done).
    private func placeSpacesHistory() async {
        guard let database else { return }
        let began = ProcessInfo.processInfo.systemUptime
        do {
            guard let placed = try await database.placeHistoryOnce(at: now()) else { return }
            let ms = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            Self.meetingLogger.notice("Spaces history pass placed \(placed, privacy: .public) cards in \(ms, privacy: .public) ms")
        } catch { Self.meetingLogger.error("Spaces history pass failed: \(error.localizedDescription)") }
    }
    @ObservationIgnored private(set) var lastReconcileStart: Date?
    public func reconcileMeetings(startup: Bool = false) async {
        guard let meetingReconciler, let calendarModel, !Task.isCancelled else { return }
        lastReconcileStart = Date()
        do {
            let completed = try await meetingReconciler.reconcile(.init(now: now(), timeZone: timeZone,
                firstLaunch: preferences.firstLaunch, lastReconcile: calendarModel.preferences.lastReconcile,
                startup: startup, disabledIDs: calendarModel.preferences.disabledIDs))
            if let completed { calendarModel.preferences.lastReconcile = completed }
            calendarModel.recordReconcile(nil)
        } catch {
            if error is CancellationError || Task.isCancelled { return }
            Self.meetingLogger.error("Calendar reconciliation failed: \(error.localizedDescription)")
            // Settings › General shows it with Try again; it survives a relaunch.
            calendarModel.recordReconcile(SyncFailure(message: error.localizedDescription, date: now()))
        }
    }
    private func matchImportedRecording(_ recording: PlaudRecording) async {
        guard let meetingReconciler else { return }
        do {
            try await meetingReconciler.linkImported(noteID: AppDatabase.noteID(for: recording.id), start: recording.start,
                timeZone: timeZone, disabledIDs: calendarModel?.preferences.disabledIDs ?? [])
        } catch { Self.meetingLogger.error("Imported recording matching failed: \(error.localizedDescription)") }
    }
    public func openMeetingPicker() {
        guard let recording = selectedNote?.recording, finishHeaderEditingForSearch() else { return }
        picker = .meeting(recording.id); pickerQuery = ""; pickerError = nil
        Task { await refreshMeetingPicker() }
    }
    public func openRecordingPicker() {
        guard let meeting = selectedNote?.meeting, finishHeaderEditingForSearch() else { return }
        picker = .recording(meeting.id); pickerQuery = ""; pickerError = nil
        resetRecordingHighlight()
    }
    /// End the old field editor in the initiating action, before SwiftUI mounts
    /// the search field. A failed header save keeps its draft and blocks the switch.
    private func finishHeaderEditingForSearch() -> Bool {
        if let id = renamingNoteID, renameFailures[id] != nil { return false }
        if let id = editingDescriptionID, descriptionFailures[id] != nil { return false }
        let hadEditor = renamingNoteID != nil || editingDescriptionID != nil
        _ = finishTitleEditing()
        _ = finishDescriptionEditing()
        let closed = renamingNoteID == nil && editingDescriptionID == nil
        if hadEditor && closed { NSApp?.keyWindow?.makeFirstResponder(nil) }
        return closed
    }
    public func closeNotePicker() {
        pickerGeneration = UUID(); picker = nil; pickerEvents = []; pickerLoading = false; pickerError = nil
    }
    public func refreshMeetingPicker() async {
        guard case .meeting(let id) = picker, let note = notes.first(where: { $0.id == id }) else { return }
        let generation = UUID(); pickerGeneration = generation; pickerLoading = true
        do {
            let events = try await meetingReconciler?.chooseMeetings(around: note.date, timeZone: timeZone,
                disabledIDs: calendarModel?.preferences.disabledIDs ?? []) ?? []
            guard pickerGeneration == generation, picker == .meeting(id) else { return }
            pickerEvents = events; pickerLoading = false; pickerError = nil
        } catch {
            guard pickerGeneration == generation else { return }
            pickerError = error.localizedDescription; pickerLoading = false
        }
    }
    public var filteredMeetingOptions: [CalendarEvent] {
        pickerEvents.filter { MeetingRules.matches($0.title, pickerQuery) }.sorted {
            $0.start == $1.start ? $0.calendarItemExternalID < $1.calendarItemExternalID : $0.start < $1.start
        }
    }
    private func resetMeetingHighlight() { meetingHighlight.set(filteredMeetingOptions.first?.id) }
    func highlightMeeting(_ id: CalendarEvent.Identity) { meetingHighlight.hover(id) }
    func moveMeetingHighlight(_ delta: Int) {
        let options = filteredMeetingOptions
        guard !options.isEmpty else { meetingHighlight.set(nil); return }
        let current = options.firstIndex { $0.id == highlightedMeetingID } ?? 0
        meetingHighlight.moveSet(options[min(max(0, current + delta), options.count - 1)].id)
    }
    func chooseHighlightedMeeting() async {
        guard let event = filteredMeetingOptions.first(where: { $0.id == highlightedMeetingID }) else { return }
        await chooseMeeting(event)
    }
    private func resetRecordingHighlight() {
        guard case .recording = picker else { recordingHighlight.set(nil); return }
        recordingHighlight.set(recordingOptions.first?.id)
    }
    private func syncRecordingHighlight() {
        guard case .recording = picker else { return }
        let options = recordingOptions
        if let current = highlightedRecordingID, options.contains(where: { $0.id == current }) { return }
        recordingHighlight.set(options.first?.id)
    }
    func highlightRecording(_ id: UUID) { recordingHighlight.hover(id) }
    func moveRecordingHighlight(_ delta: Int) {
        let options = recordingOptions
        guard !options.isEmpty else { recordingHighlight.set(nil); return }
        let current = options.firstIndex { $0.id == highlightedRecordingID } ?? 0
        recordingHighlight.moveSet(options[min(max(0, current + delta), options.count - 1)].id)
    }
    func attachHighlightedRecording() async {
        guard let recording = recordingOptions.first(where: { $0.id == highlightedRecordingID }) else { return }
        await attachRecording(recording.id)
    }
    public var recordingOptions: [NoteRow] {
        guard case .recording(let id) = picker, let meeting = meetingSnapshot.meetings.first(where: { $0.id == id }) else { return [] }
        let interval = MeetingRules.nearbyDay(meeting.date, timeZone: timeZone)
        return notes.filter { $0.recordingID == nil && $0.date >= interval.start && $0.date < interval.end && MeetingRules.matches($0.title, pickerQuery) }.sorted {
            let a = abs($0.date.timeIntervalSince(meeting.date)), b = abs($1.date.timeIntervalSince(meeting.date))
            return a == b ? $0.id.uuidString < $1.id.uuidString : a < b
        }
    }
    public func chooseMeeting(_ event: CalendarEvent) async {
        guard case .meeting(let noteID) = picker else { return }
        let generation = UUID(); pickerGeneration = generation
        do {
            try await database?.link(noteID: noteID, to: event)
            guard pickerGeneration == generation else { return }
            closeNotePicker()
        } catch {
            guard pickerGeneration == generation else { return }
            pickerError = error.localizedDescription
        }
    }
    public func attachRecording(_ id: UUID) async {
        guard case .recording(let meetingID) = picker else { return }
        let generation = UUID(); pickerGeneration = generation
        do {
            try await database?.attach(noteID: id, to: meetingID)
            guard pickerGeneration == generation else { return }
            if selectedID == meetingID { tabSelectionID = id }
            selectedID = id; closeNotePicker()
        } catch {
            guard pickerGeneration == generation else { return }
            pickerError = error.localizedDescription
        }
    }
    // MARK: Meeting documents

    /// The documents of the selected card, in chip order (first in Resources).
    public private(set) var selectedDocuments: [MeetingDocument] = []
    public private(set) var documentsError: String?
    /// Document icons and the opener for in-text document links.
    @ObservationIgnored public private(set) var documentLinks = DocumentLinks()
    @ObservationIgnored private var documentLinksObservation: AnyDatabaseCancellable?
    private func observeDocumentLinks() {
        documentLinksObservation?.cancel()
        documentLinksObservation = database?.observeDocumentLinkEntries(onError: { _ in
            // Chips keep their last icons; the meeting observation reports database errors.
        }, onChange: { [weak self] entries in self?.documentLinks.update(entries) })
    }
    /// The document shown in place of the tabs; `context` is the breadcrumb card.
    public private(set) var documentPage: DocumentPageState?
    /// Live row of the open document; nil after it is deleted.
    public private(set) var currentDocument: MeetingDocument?
    public private(set) var documentLoaded = false
    public private(set) var renamingDocumentID: UUID?
    public var documentTitleDraft = "" {
        didSet {
            if documentTitleDraft != oldValue, documentTitleFailed {
                documentTitleFailed = false
                documentError = nil
            }
        }
    }
    public private(set) var documentError: String?
    /// The document waiting for the owner's answer in the delete confirmation.
    public private(set) var pendingDocumentDeletion: MeetingDocument?
    @ObservationIgnored private var originalDocumentTitle = ""
    @ObservationIgnored private var documentTitleFailed = false
    @ObservationIgnored private(set) var documentTitleEditSession = UUID()
    @ObservationIgnored private var followingDocumentContext = false
    @ObservationIgnored private var documentsObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observedDocumentsID: UUID?
    @ObservationIgnored private var documentObservation: AnyDatabaseCancellable?

    public struct DocumentPageState: Equatable {
        public let id: UUID
        public internal(set) var context: UUID
        /// The calendar meeting of the context, to follow it onto a recording.
        var contextMeetingID: UUID?
    }

    private func updateDocumentsSelection() {
        guard databaseError == nil, let note = selectedNote else {
            documentsObservation?.cancel(); observedDocumentsID = nil
            selectedDocuments = []; documentsError = nil
            return
        }
        let id = note.id
        guard observedDocumentsID != id else { return }
        documentsObservation?.cancel(); observedDocumentsID = id
        selectedDocuments = []; documentsError = nil
        documentsObservation = database?.observeDocuments(forCard: id, onError: { [weak self] _ in
            guard let self, self.selectedID == id else { return }
            self.documentsError = "Could not load documents. Try again."
        }, onChange: { [weak self] documents in
            guard let self, self.selectedID == id else { return }
            self.selectedDocuments = documents; self.documentsError = nil
        })
    }

    /// Titles of the document's meetings, for the delete confirmation.
    public func documentMeetingTitles(_ document: MeetingDocument) -> [String] {
        return document.meetings.map { id in
            feedItems.first { $0.id == id }?.title ?? resolved.cardsByID[id]?.title ?? "Untitled meeting"
        }
    }

    /// «+» › New document…: creates Untitled on the selected meeting and opens it
    /// with the caret in the title. A live calendar meeting is stored first.
    public func createDocument() {
        guard let database, let note = selectedNote, finishHeaderEditingForSearch() else { return }
        do {
            let live = note.meeting.flatMap { meeting in
                meetingSnapshot.meetings.contains { $0.id == meeting.id } || note.recording != nil ? nil : meeting
            }
            let document = try database.createDocument(on: writeTarget(note.id), materializing: live, timeZone: timeZone)
            documentError = nil
            openDocument(document.id)
            beginDocumentRenaming()
        } catch { documentError = "Cannot create document. " + error.localizedDescription }
    }
    /// Opens a document of the selected meeting in place of the tabs.
    public func openDocument(_ id: UUID) {
        guard let context = selectedID, finishHeaderEditingForSearch() else { return }
        closeNotePicker()
        if documentPage != nil { closeDocumentPage() }
        notesModel?.closeReportingError()
        documentPage = DocumentPageState(id: id, context: context, contextMeetingID: selectedNote?.meeting?.id)
        currentDocument = selectedDocuments.first { $0.id == id }
        documentLoaded = currentDocument != nil
        observeOpenDocument(id)
    }
    /// A `since://document/<uuid>` link in a document, Notes or Summary.
    /// The breadcrumb stays on the current meeting when the document is on it,
    /// otherwise moves to the document's first meeting. An unknown or deleted
    /// document does nothing.
    public func openDocumentLink(_ id: UUID) {
        guard let database, let document = try? database.document(id), let first = document.meetings.first else { return }
        let context = selectedID.flatMap { document.meetings.contains($0) ? $0 : nil } ?? first
        guard documentPage?.id != id || selectedID != context else { return }
        guard finishHeaderEditingForSearch() else { return }
        // Selecting another meeting closes the open page with a save, as navigation does.
        if selectedID != context { selectedID = context }
        guard selectedID == context, selectedNote != nil else { return }
        openDocument(id)
    }
    /// The breadcrumb's meeting: back to the meeting page, saving the document.
    public func closeDocument() {
        guard documentPage != nil else { return }
        closeDocumentPage()
    }
    private func closeDocumentPage() {
        if !documentTitleFailed { _ = finishDocumentTitleEditing() }
        documentTitleFailed = false
        clearDocumentTitleEditing()
        notesModel?.closeReportingError()
        documentObservation?.cancel(); documentObservation = nil
        documentPage = nil; currentDocument = nil; documentLoaded = false
    }
    private func observeOpenDocument(_ id: UUID) {
        documentObservation?.cancel()
        documentObservation = database?.observeDocument(id, onError: { [weak self] error in
            guard let self, self.documentPage?.id == id else { return }
            self.documentError = error.localizedDescription
        }, onChange: { [weak self] document in
            guard let self, self.documentPage?.id == id else { return }
            self.currentDocument = document; self.documentLoaded = true
            if let document { self.keepDocumentContext(document) }
        })
    }
    /// Losing the breadcrumb card while the document lives moves the context to
    /// the card that took over its meeting, otherwise to the first remaining one.
    private func keepDocumentContext(_ document: MeetingDocument) {
        guard let open = documentPage, !document.meetings.contains(open.context) else { return }
        let successor = open.contextMeetingID.flatMap { meeting in
            document.meetings.first { id in resolved.cardsByID[id]?.meeting?.id == meeting }
        }
        if let next = successor ?? document.meetings.first { followDocumentContext(to: next) }
    }
    private func remainingDocumentContext(excluding id: UUID) -> UUID? {
        guard let open = documentPage, open.context == id,
              let document = try? database?.document(open.id) else { return nil }
        return document.meetings.first { card in card != id && resolved.cardsByID[card] != nil }
    }
    /// Moves the selection without closing the document page or its editor.
    private func followDocumentContext(to id: UUID) {
        guard var open = documentPage else { selectedID = id; return }
        open.context = id
        open.contextMeetingID = resolved.cardsByID[id]?.meeting?.id
            ?? open.contextMeetingID
        documentPage = open
        followingDocumentContext = true
        defer { followingDocumentContext = false }
        selectedID = id
    }

    public func beginDocumentRenaming() {
        guard let open = documentPage, renamingDocumentID == nil else { return }
        originalDocumentTitle = currentDocument?.title ?? ""
        documentTitleDraft = originalDocumentTitle
        documentTitleFailed = false
        documentTitleEditSession = UUID()
        renamingDocumentID = open.id
    }
    @discardableResult public func saveDocumentTitle() -> Bool {
        guard renamingDocumentID != nil else { return true }
        do {
            try flushDocumentTitle(force: true)
            documentTitleFailed = false
            clearDocumentTitleEditing()
            return true
        } catch {
            documentTitleFailed = true
            return false
        }
    }
    /// Enter, Tab, focus loss and navigation save the title; blank stays Untitled.
    @discardableResult public func finishDocumentTitleEditing() -> Bool {
        guard renamingDocumentID != nil else { return true }
        if documentTitleFailed {
            clearDocumentTitleEditing()
            return true
        }
        return saveDocumentTitle()
    }
    @discardableResult func finishDocumentTitleEditing(for id: UUID, session: UUID, kind: DSInPlaceTextEditor.CommitKind = .blur) -> Bool {
        guard renamingDocumentID == id, documentTitleEditSession == session else { return true }
        return kind == .submit ? saveDocumentTitle() : finishDocumentTitleEditing()
    }
    public func cancelDocumentTitleEditing() {
        if documentTitleFailed { documentError = nil }
        documentTitleFailed = false
        clearDocumentTitleEditing()
    }
    func cancelDocumentTitleEditing(for id: UUID, session: UUID) {
        guard renamingDocumentID == id, documentTitleEditSession == session else { return }
        cancelDocumentTitleEditing()
    }
    private func clearDocumentTitleEditing() {
        renamingDocumentID = nil; documentTitleDraft = ""; originalDocumentTitle = ""
        documentTitleEditSession = UUID()
    }
    private func flushDocumentTitle(force: Bool = false) throws {
        guard let id = renamingDocumentID, (force || !documentTitleFailed), documentTitleDraft != originalDocumentTitle else { return }
        do {
            let saved = try database?.updateDocument(id, title: documentTitleDraft)
            originalDocumentTitle = documentTitleDraft
            if let saved, currentDocument?.id == id { currentDocument = saved }
            documentError = nil
        } catch {
            documentError = error is CardUpdateError ? "Title must be a single line of 200 characters or fewer."
                : "Cannot save title. " + error.localizedDescription
            throw error
        }
    }
    /// The meeting icon picker; Reset returns to the gray document icon.
    public func setDocumentIcon(_ icon: CardIcon) -> Bool {
        guard let open = documentPage else { return false }
        let value: CardIcon
        switch icon {
        case .recolorLucide(let color, _):
            // The picker recolors the current Lucide; the default glyph is file-text.
            let parts = (currentDocument?.icon ?? "").split(separator: ":", maxSplits: 1).map(String.init)
            value = .lucide(parts.count == 2 && parts[0] == "lucide" ? parts[1] : DSDocumentIcon.defaultGlyph, color: color)
        default: value = icon
        }
        do {
            let saved = try database?.updateDocument(open.id, icon: value)
            if let saved { currentDocument = saved }
            documentError = nil
            return true
        } catch { documentError = "Cannot save icon. " + error.localizedDescription; return false }
    }
    /// Chip menu › Remove from meeting (only for a document on several meetings).
    public func removeDocumentFromMeeting(_ document: MeetingDocument) async {
        guard let card = selectedID, let notesModel else { return }
        do { try await notesModel.removeDocument(document.id, fromCard: card); documentError = nil }
        catch { documentError = "Cannot remove document. " + error.localizedDescription }
    }
    /// Chip menu › Delete document…: asks first, listing its meetings.
    public func requestDocumentDeletion(_ document: MeetingDocument) {
        closeNotePicker()
        pendingDocumentDeletion = document
    }
    public func cancelDocumentDeletion() { pendingDocumentDeletion = nil }
    public func confirmDocumentDeletion() async {
        guard let document = pendingDocumentDeletion, let notesModel else { return }
        pendingDocumentDeletion = nil
        do { try await notesModel.deleteDocument(document.id); documentError = nil }
        catch { documentError = "Cannot delete document. " + error.localizedDescription }
    }
    /// Copy on the document page: the editor text, including unsaved edits.
    var documentCopy: DocumentCopy {
        DocumentCopy(documentID: documentPage?.id, notes: notesModel)
    }

    /// DateFormatter creation is expensive; Home formats every row, so keep one per pattern.
    private struct FormatterKey: Hashable {
        let template: String
        let format: TimeFormat
        let zone: TimeZone
    }
    @ObservationIgnored private var formatters: [FormatterKey: DateFormatter] = [:]
    public func formatted(_ date: Date, _ format: String) -> String {
        let key = FormatterKey(template: format, format: timeFormat, zone: displayTimeZone)
        if let formatter = formatters[key] { return formatter.string(from: date) }
        let formatter = timeFormat.formatter(format, timeZone: displayTimeZone)
        formatters[key] = formatter
        return formatter.string(from: date)
    }
}
