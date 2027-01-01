import Observation
import Foundation
import AppKit
import Combine
import GRDB
import MarkdownEngine

public struct CardIDChange: Equatable, Sendable {
    public let from: UUID
    public let to: UUID
}

public enum AppendNotesResult: String, Sendable {
    case added, alreadyAdded, noSuchMeeting
}

/// Refusal of a programmatic edit of the open Notes editor. Text, selection
/// and undo history stay unchanged.
enum NotesEditorEditRefusal: Error, Equatable {
    /// The card has no mounted, attached editor (or an identity change is running).
    case editorUnavailable
    /// The owner kept composing with an input method until the timeout.
    case ownerComposing
    /// The page closed or switched while waiting.
    case pageChanged
    case engine(MarkdownProgrammaticEditRefusal)
}

/// Each card-text owner registers its transaction operations here. Notes editor
/// can add noteBodies and subscribe its buffer without replacing link/reconcile.
public struct CardTextTable: Sendable {
    public let name: String
    let move: @Sendable (Database, UUID, UUID) throws -> Void
    /// Returns ids of dependent documents removed together with the card's text.
    let erase: @Sendable (Database, UUID) throws -> Set<UUID>
    let hasText: @Sendable (Database, UUID) throws -> Bool
    let eraseAll: @Sendable (Database) throws -> Void
    public init(name: String, move: @escaping @Sendable (Database, UUID, UUID) throws -> Void,
                erase: @escaping @Sendable (Database, UUID) throws -> Void,
                hasText: @escaping @Sendable (Database, UUID) throws -> Bool) {
        self.init(name: name, move: move, erasingDocuments: { try erase($0, $1); return [] }, hasText: hasText,
                  eraseAll: { try $0.execute(sql: "DELETE FROM \(name.quotedDatabaseIdentifier)") })
    }
    /// For owners spanning several tables, such as documents with their card links.
    init(name: String, move: @escaping @Sendable (Database, UUID, UUID) throws -> Void,
         erasingDocuments erase: @escaping @Sendable (Database, UUID) throws -> Set<UUID>,
         hasText: @escaping @Sendable (Database, UUID) throws -> Bool,
         eraseAll: @escaping @Sendable (Database) throws -> Void) {
        self.name = name; self.move = move; self.erase = erase; self.hasText = hasText; self.eraseAll = eraseAll
    }
}

public final class CardTextTransaction {
    let database: Database
    private let tables: [CardTextTable]
    private(set) var changes: [CardIDChange] = []
    private(set) var updatedBodies: Set<UUID> = []
    private(set) var erasedIDs: Set<UUID> = []
    /// Documents deleted because their last card link was erased in this transaction.
    private(set) var erasedDocumentIDs: Set<UUID> = []
    private(set) var erasedAll = false
    /// A plain database write (no editor boundary) that must not move or erase card
    /// texts: any such change throws `needsEditorBoundary` and rolls back.
    let refusesTextChanges: Bool
    struct NeedsEditorBoundary: Error {}
    init(database: Database, tables: [CardTextTable], refusesTextChanges: Bool = false) {
        self.database = database; self.tables = tables; self.refusesTextChanges = refusesTextChanges
    }
    struct Draft: Sendable {
        let id: UUID, kind: NotesTextKind, text: String, date: Date, agentRevision: Int64?
    }
    /// Editor text a recording edit's lock kept from saving. The edit saves it once its lock is gone,
    /// before it moves or erases the card, so typing during the edit is never dropped.
    var lockedDraft: Draft?
    func saveLockedDraft() throws {
        guard let draft = lockedDraft else { return }
        lockedDraft = nil
        try NotesModel.persist(draft.text, kind: draft.kind, for: draft.id, at: draft.date,
                               agentRevision: draft.agentRevision, in: database)
    }
    /// A change that may need the editor flushed first (deleting a card the owner may be typing into).
    func requireEditorBoundary() throws { if refusesTextChanges { throw NeedsEditorBoundary() } }
    public func move(from: UUID, to: UUID) throws {
        guard from != to else { return }
        try requireEditorBoundary()
        for table in tables { try table.move(database, from, to) }
        changes.append(CardIDChange(from: from, to: to))
    }
    /// Deleting a recording transfers only Notes, never its summary or other metadata.
    func moveOwnerNotes(from: UUID, to: UUID) throws {
        try requireEditorBoundary()
        guard try CardTextTable.bodies.hasText(database, from) else { return }
        try CardTextTable.bodies.move(database, from, to)
        updatedBodies.insert(to)
    }
    public func erase(_ id: UUID) throws {
        try requireEditorBoundary()
        for table in tables { erasedDocumentIDs.formUnion(try table.erase(database, id)) }
        erasedIDs.insert(id)
    }
    public func eraseAll() throws { try requireEditorBoundary(); for table in tables { try table.eraseAll(database) }; erasedAll = true }
    public func hasText(_ id: UUID) throws -> Bool { try tables.contains { try $0.hasText(database, id) } }
}

/// The text a mounted editor page owns: a card's Notes (`noteBodies`, the id
/// follows identity changes) or a meeting document (`documents.body`, fixed id).
enum NotesTextKind: Equatable, Sendable { case notes, document }

struct NotesPage: Equatable {
    enum State: Equatable { case loading, ready(String), deleting(String), deleted, failed(String) }
    let owner: UUID
    var id: UUID
    var kind: NotesTextKind = .notes
    var document = UUID()
    var state: State
    var editorText: String? {
        switch state { case .ready(let text), .deleting(let text): text; default: nil }
    }
}
private struct CardTextChanges: Sendable {
    let moves: [CardIDChange]
    let updatedBodies: Set<UUID>
    let erasedIDs: Set<UUID>
    let erasedDocumentIDs: Set<UUID>
    let erasedAll: Bool
}

/// Serializes identity changes on MainActor. The database retains this model;
/// callbacks run only after commit, so a failed link cannot move an editor buffer.
@MainActor @Observable public final class NotesModel {
    /// The card whose Notes the editor owns. Nil while a document is open, so
    /// agent appends to that card's Notes go to the database, never the editor.
    public private(set) var cardID: UUID?
    /// The meeting document the editor owns, nil while Notes are open.
    public private(set) var documentID: UUID?
    /// Id of the text the attached editor owns: a card for Notes, a document id.
    @ObservationIgnored private var editorID: UUID?
    @ObservationIgnored private var editorKind: NotesTextKind = .notes
    @ObservationIgnored public private(set) var buffer = "" {
        didSet {
            if isEmpty != buffer.isEmpty { isEmpty = buffer.isEmpty }
            let copyable = Self.isCopyable(buffer)
            if hasCopyableText != copyable { hasCopyableText = copyable }
        }
    }
    public private(set) var isEmpty = true
    private(set) var hasCopyableText = false
    public private(set) var isDirty = false
    public private(set) var error: String?
    let formatBus = NotesFormatBus()
    @ObservationIgnored private var textView: NSTextView?
    @ObservationIgnored private var editorCardIsResolved = false
    @ObservationIgnored private var editorOwner: UUID?
    @ObservationIgnored private var editorDocument: UUID?
    /// Optional hook notified on owner character edits so cloud item sync can hold back while typing (U7).
    @ObservationIgnored var onTypingActivity: (() -> Void)?
    @ObservationIgnored private var storageObserver: NSObjectProtocol?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var writeGeneration = UUID()
    @ObservationIgnored private var cancelDebounce: (() -> Void)?
    @ObservationIgnored private var cancelDeadline: (() -> Void)?
    @ObservationIgnored private var pendingAppends: [String] = []
    /// A recording edit owns the editor text until its transaction returns: it saves the text itself,
    /// and a save from a resign or a timer would land after it on a card the edit moved or erased.
    @ObservationIgnored private var editorTextHeldByEdit = false
    @ObservationIgnored private var cancelAppendPoll: (() -> Void)?
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
    private let now: () -> Date

    private(set) var page: NotesPage?
    @ObservationIgnored private var transactionDepth = 0
    private(set) var identityTransactionActive = false
    private unowned let database: AppDatabase
    @ObservationIgnored weak var recordings: MeetingRecording?
    nonisolated static let cardTables: [CardTextTable] = [.summaries, .bodies, .links, .profiles, .titles, .documents, .promises, .spaces]
    @ObservationIgnored private var tables = NotesModel.cardTables
    var registeredTables: [CardTextTable] { tables }
    @ObservationIgnored private var changingCards = false
    @ObservationIgnored private var changeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var subscribers: [(UUID, (CardIDChange) -> Void)] = []
    @ObservationIgnored private var flushSubscribers: [(UUID, () throws -> Void)] = []
    public convenience init(database: AppDatabase) {
        self.init(database: database, now: Date.init) { delay, action in
            let timer = Timer(timeInterval: delay, repeats: false) { _ in
                MainActor.assumeIsolated { action() }
            }
            RunLoop.main.add(timer, forMode: .common)
            return { timer.invalidate() }
        }
    }
    init(database: AppDatabase, now: @escaping () -> Date,
         schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void) {
        self.database = database; self.now = now; self.schedule = schedule
        let center = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification] {
            lifecycleObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveReportingError() }
            })
        }
        lifecycleObservers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow, self.textView?.window === window else { return }
                self.saveReportingError()
            }
        })
    }
    deinit {
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
        cancelDebounce?(); cancelDeadline?(); cancelAppendPoll?()
    }


    public func register(_ table: CardTextTable) {
        precondition(!changingCards, "Register card text tables before changing cards")
        precondition(!tables.contains { $0.name == table.name }, "Card text table already registered")
        tables.append(table)
    }
    @discardableResult public func onCardIDChange(_ callback: @escaping (CardIDChange) -> Void) -> UUID {
        let token = UUID(); subscribers.append((token, callback)); return token
    }
    public func removeSubscriber(_ token: UUID) { subscribers.removeAll { $0.0 == token } }
    /// Header drafts participate even when the Notes tab has no mounted editor.
    @discardableResult func onFlush(_ callback: @escaping () throws -> Void) -> UUID {
        let token = UUID(); flushSubscribers.append((token, callback)); return token
    }
    func removeFlushSubscriber(_ token: UUID) { flushSubscribers.removeAll { $0.0 == token } }
    private func acquireCardWrite() async {
        if changingCards {
            await withCheckedContinuation { changeWaiters.append($0) }
        } else { changingCards = true }
    }
    private func releaseCardWrite() {
        if changeWaiters.isEmpty { changingCards = false }
        else { changeWaiters.removeFirst().resume() }
    }
    /// Returns the documents deleted with their last card in this transaction.
    @discardableResult
    public func changeCards(_ change: @escaping @Sendable (Database, CardTextTransaction) throws -> Void) async throws -> Set<UUID> {
        try await changeCards(deferringFlushForLockedOperation: nil, change)
    }
    @discardableResult
    func changeCards(deferringFlushForLockedOperation operation: UUID?,
                     _ change: @escaping @Sendable (Database, CardTextTransaction) throws -> Void) async throws -> Set<UUID> {
        await acquireCardWrite()
        defer { releaseCardWrite() }
        try Task.checkCancellation()
        let snapshot = page, editor = textView
        let wasEditable = editor?.isEditable ?? false
        beginTransaction()
        editor?.isEditable = false
        defer {
            endTransaction()
            if let snapshot, ownsEditor(editor, page: snapshot) { editor?.isEditable = wasEditable }
        }
        var deferredLockedFlush = false
        var lockedDraft: CardTextTransaction.Draft?
        do {
            try flush()
        } catch let dbError as DatabaseError where operation != nil
                && dbError.resultCode == .SQLITE_CONSTRAINT
                && dbError.message == AppDatabase.editInProgress {
            let holdsLock = (try? await database.writer.read { db in
                try Int.fetchOne(db, sql: "SELECT 1 FROM recordingEditLocks WHERE operation = ?",
                                 arguments: [operation!.uuidString]) != nil
            }) == true
            guard holdsLock else { throw dbError }
            if error == dbError.localizedDescription { error = nil }
            deferredLockedFlush = true
            if isDirty || !pendingAppends.isEmpty, let id = editorID, let owner = editorOwner, let document = editorDocument,
               isCurrentPage(owner: owner, id: id, document: document) {
                lockedDraft = CardTextTransaction.Draft(id: id, kind: editorKind, text: effectiveEditorText(), date: now(),
                                                        agentRevision: agentDocumentRevisions[id])
                cancelTimers()
                writeGeneration = UUID()
                editorTextHeldByEdit = true
            }
        }
        defer { editorTextHeldByEdit = false }
        let reloadPendingAppends = !pendingAppends.isEmpty
        if reloadPendingAppends, let current = page {
            // A boundary commits the composition plus its queued tail. Retire
            // this native document before awaiting SQLite: a late dismantle or
            // window-close flush must never recreate the old card id.
            detachEditor()
            var next = current; next.document = UUID(); next.state = .loading; page = next
        }
        let registeredTables = tables
        let changes = try await database.writer.write { [lockedDraft] db in
            let texts = CardTextTransaction(database: db, tables: registeredTables)
            texts.lockedDraft = lockedDraft
            try change(db, texts)
            return CardTextChanges(moves: texts.changes, updatedBodies: texts.updatedBodies, erasedIDs: texts.erasedIDs,
                                   erasedDocumentIDs: texts.erasedDocumentIDs, erasedAll: texts.erasedAll)
        }
        editorTextHeldByEdit = false
        applyCommittedChanges(changes, reloadPendingAppends: reloadPendingAppends)
        refreshEditorResolution()
        for change in changes.moves { for (_, callback) in subscribers { callback(change) } }
        if deferredLockedFlush { saveReportingError() }
        return changes.erasedDocumentIDs
    }
    private func beginTransaction() {
        transactionDepth += 1
        if transactionDepth == 1 { identityTransactionActive = true }
    }
    private func endTransaction() {
        transactionDepth -= 1
        if transactionDepth == 0 {
            identityTransactionActive = false
            // A fresh read belongs to the page currently mounted, never the
            // captured editor of the operation which has just completed.
            if let page { loadPage(owner: page.owner) }
        }
    }
    private func applyCommittedChanges(_ changes: CardTextChanges, reloadPendingAppends: Bool) {
        guard let current = page, isCurrentPage(owner: current.owner, id: current.id, document: current.document) else { return }
        if current.kind == .document {
            // A document keeps its id across card moves; it ends only with its last card.
            if changes.erasedAll || changes.erasedDocumentIDs.contains(current.id) { markDocumentDeleted(current) }
            return
        }
        if changes.erasedAll || changes.erasedIDs.contains(current.id) {
            if ownsEditor(textView, page: current) { detachEditor() }
            var next = current; next.state = .deleted; page = next
            return
        }
        var destination = current.id, affected = false
        for change in changes.moves {
            if change.from == destination { destination = change.to; affected = true }
            else if change.to == destination { affected = true }
        }
        guard affected || reloadPendingAppends || changes.updatedBodies.contains(current.id) else { return }
        if ownsEditor(textView, page: current) { detachEditor() }
        var next = current
        next.id = destination; next.document = UUID(); next.state = .loading
        page = next
    }
    func isCurrentPage(owner: UUID, id: UUID, document: UUID? = nil) -> Bool {
        page?.owner == owner && page?.id == id && (document == nil || page?.document == document)
    }
    func canAttach(owner: UUID, id: UUID, document: UUID) -> Bool {
        guard let current = page, isCurrentPage(owner: owner, id: id, document: document), !identityTransactionActive,
              case .ready = current.state else { return false }
        return true
    }
    private func ownsEditor(_ editor: NSTextView?, page snapshot: NotesPage) -> Bool {
        editor != nil && textView === editor && editorOwner == snapshot.owner && editorID == snapshot.id
            && editorKind == snapshot.kind
            && editorDocument == snapshot.document
            && isCurrentPage(owner: snapshot.owner, id: snapshot.id, document: snapshot.document)
    }
    func mountPage(owner: UUID, id: UUID, kind: NotesTextKind = .notes) throws {
        if isCurrentPage(owner: owner, id: id) { return }
        try closeEditor()
        page = NotesPage(owner: owner, id: id, kind: kind, state: .loading)
        error = nil
        loadPage(owner: owner)
    }
    func loadPage(owner: UUID) {
        guard let current = page, current.owner == owner, !identityTransactionActive else { return }
        switch current.state { case .loading, .failed: break; default: return }
        do {
            let stored = try storedText(current.kind, id: current.id)
            guard isCurrentPage(owner: owner, id: current.id, document: current.document) else { return }
            var next = current; next.state = stored.map { .ready($0) } ?? .deleted; page = next
        } catch {
            guard isCurrentPage(owner: owner, id: current.id, document: current.document) else { return }
            var next = current; next.state = .failed(error.localizedDescription); page = next
        }
    }
    func retryPage(owner: UUID) {
        guard var current = page, current.owner == owner else { return }
        current.state = .loading; page = current; loadPage(owner: owner)
    }
    func unmountPage(owner: UUID) {
        guard page?.owner == owner else { return }
        do { try closeEditor() } catch { self.error = error.localizedDescription }
    }
    func releaseEditor(owner: UUID, id: UUID, document: UUID) {
        guard isCurrentPage(owner: owner, id: id, document: document), editorOwner == owner else { return }
        do { try flush(); detachEditor() } catch { self.error = error.localizedDescription }
    }
    /// Nil only for a document that no longer exists.
    private func storedText(_ kind: NotesTextKind, id: UUID) throws -> String? {
        switch kind {
        case .notes: return try storedBody(for: id)
        case .document:
            return try database.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM documents WHERE id = ?", arguments: [id.uuidString])
            }
        }
    }
    private func storedBody(for id: UUID) throws -> String {
        try database.writer.read {
            try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) ?? ""
        }
    }
    public func body(for id: UUID) throws -> String {
        if let current = page, current.id == id, ownsEditor(textView, page: current) { return effectiveEditorText() }
        return try storedBody(for: id)
    }
    /// Read only the mounted page, including native edits before autosave.
    /// A stale page must never supply another note's Copy action.
    func copyText(for id: UUID) -> String? {
        guard let current = page, current.id == id, case .ready(let initial) = current.state else { return nil }
        let text = ownsEditor(textView, page: current) ? effectiveEditorText() : initial
        return Self.isCopyable(text) ? text : nil
    }
    private static func isCopyable(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Also used by callers with no editor. Never writes through the engine binding.
    public func setBody(_ body: String, for id: UUID, at date: Date? = nil) throws {
        precondition(cardID != id, "Open Notes must be edited through text storage")
        try write(body, kind: .notes, for: id, at: date)
    }
    /// The only agent write API. Identity changes and appends share admission so
    /// a suspended identity transaction cannot append under a stale meeting id.
    /// Empty input is an error for the transport to report, never an empty block.
    public func appendNotes(_ id: UUID, text: String) async throws -> AppendNotesResult {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CardReadError.invalid("Notes text must not be empty.") }
        try AgentInput.checkNotes(text)
        await acquireCardWrite()
        defer { releaseCardWrite() }
        try Task.checkCancellation()
        var result = try await appendPersistedNotes(id, text: text)
        // The open editor changed while the database decided: decide again for the new one.
        for _ in 0..<3 where result.1 == nil && result.0 != cardID { result = try await appendPersistedNotes(id, text: text) }
        if let outcome = result.1 {
            if outcome == .added, var current = page, current.id == result.0, case .ready = current.state,
               !ownsEditor(textView, page: current) {
                // A loaded page without an editor yet: read the body again with the block.
                current.state = .loading; page = current
                loadPage(owner: current.owner)
            }
            return outcome
        }
        guard let current = page, ownsEditor(textView, page: current) else {
            throw CardReadError.invalid("Notes editor is unavailable.")
        }
        if Self.endsWithBlock(effectiveEditorText(), text) { return .alreadyAdded }
        guard try !database.editLocked(current.id) else { throw CardReadError.invalid(AppDatabase.editInProgress) }
        let acceptedAppends = pendingAppends
        pendingAppends.append(text)
        if textView?.hasMarkedText() == true {
            // Persist the logical document even while the visible IME composition
            // remains untouched. Every later save includes the same pending tail.
            scheduleAppendPoll()
            saveReportingError()
        } else {
            do { try drainPendingAppends() }
            catch {
                // The drain throws only before insertion. Discard this call's
                // rejected block without losing an earlier accepted IME tail.
                pendingAppends = acceptedAppends
                if pendingAppends.isEmpty {
                    cancelAppendPoll?(); cancelAppendPoll = nil
                } else {
                    scheduleAppendPoll()
                }
                throw error
            }
        }
        return .added
    }
    /// Resolves the card and, unless the open editor owns it, appends in SQLite. The
    /// read and the write run off the main thread. The identity transaction keeps a page that
    /// mounts meanwhile loading (and unattached) until the block is stored, so no editor
    /// starts from the body before it; a nil outcome means the editor of `openID` owns it.
    private func appendPersistedNotes(_ id: UUID, text: String) async throws -> (UUID?, AppendNotesResult?) {
        let openID = cardID
        // The mounted editor already owns this canonical id. In particular an
        // idempotent append must not wait for an unrelated background writer.
        if id == openID, editorCardIsResolved { return (id, nil) }
        beginTransaction()
        defer { endTransaction() }
        let timestamp = AppDatabase.timestamp(now())
        return try await database.writer.write { db in
            let card: MeetingCard
            do { card = try MeetingCardResolver.resolve(id, in: db) }
            catch CardReadError.notFound { return (nil, .noSuchMeeting) }
            guard try !AppDatabase.editLocked(card.id, in: db) else { throw CardReadError.invalid(AppDatabase.editInProgress) }
            if card.id == openID { return (card.id, nil) }
            let body = try String.fetchOne(db, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [card.id.uuidString]) ?? ""
            if Self.endsWithBlock(body, text) { return (card.id, .alreadyAdded) }
            try Self.store(Self.appending(text, to: body), for: card.id, updatedAt: timestamp, in: db)
            return (card.id, .added)
        }
    }
    private nonisolated static func appending(_ block: String, to body: String) -> String {
        body.isEmpty ? block : body + "\n\n" + block
    }
    private nonisolated static func endsWithBlock(_ body: String, _ block: String) -> Bool {
        let end = body.lastIndex { !$0.isWhitespace }
        let trimmed = end.map { String(body[...$0]) } ?? ""
        return trimmed == block || (trimmed as NSString).hasSuffix("\n\n" + block)
    }
    private func effectiveEditorText() -> String {
        pendingAppends.reduce(textView?.string ?? buffer) { Self.appending($1, to: $0) }
    }
    private func scheduleAppendPoll() {
        guard cancelAppendPoll == nil, !pendingAppends.isEmpty, let current = page else { return }
        cancelAppendPoll = schedule(0.25) { [weak self] in
            guard let self else { return }
            self.cancelAppendPoll = nil
            guard self.isCurrentPage(owner: current.owner, id: current.id, document: current.document) else { return }
            do { try self.drainPendingAppends() }
            catch { self.error = error.localizedDescription; self.scheduleAppendPoll() }
        }
    }
    private func drainPendingAppends() throws {
        guard !pendingAppends.isEmpty, let editor = textView, let current = page,
              ownsEditor(editor, page: current) else { return }
        guard !identityTransactionActive, !editor.hasMarkedText() else { scheduleAppendPoll(); return }
        guard let storage = editor.textStorage else { throw CardReadError.invalid("Notes editor has no text storage.") }
        // Build the inserted bytes independently: CR at the end of the owner
        // text and the first LF of our separator form one Swift Character.
        let tail = (editor.string.isEmpty ? "" : "\n\n") + pendingAppends.joined(separator: "\n\n")
        let range = NSRange(location: storage.length, length: 0), selection = editor.selectedRanges
        guard editor.shouldChangeText(in: range, replacementString: tail) else {
            throw CardReadError.invalid("Notes editor declined the append.")
        }
        // Prior undo ranges may now cross the appended block, so clear
        // that history; later owner edits start a new, fully functional undo chain.
        editor.breakUndoCoalescing()
        let undo = editor.undoManager
        undo?.removeAllActions()
        let registrationEnabled = undo?.isUndoRegistrationEnabled == true
        if registrationEnabled { undo?.disableUndoRegistration() }
        defer { if registrationEnabled { undo?.enableUndoRegistration() }; editor.breakUndoCoalescing() }
        storage.replaceCharacters(in: range, with: tail)
        pendingAppends.removeAll()
        cancelAppendPoll?(); cancelAppendPoll = nil
        editor.didChangeText()
        editor.selectedRanges = selection
        saveReportingError()
    }
    // MARK: Programmatic edits of the open editor

    /// Waits until the open editor of `id` accepts a programmatic edit: no IME
    /// composition and no undo group of the current event. Throws `.ownerComposing`
    /// after `timeout`, `.pageChanged` when that page leaves meanwhile. Callers
    /// validate and apply after this returns, without another suspension.
    func waitForEditorInputPause(_ id: UUID, timeout: TimeInterval = 10) async throws {
        guard let snapshot = page, snapshot.id == id, ownsEditor(textView, page: snapshot) else {
            throw NotesEditorEditRefusal.editorUnavailable
        }
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
        while true {
            guard let editor = textView, ownsEditor(editor, page: snapshot) else { throw NotesEditorEditRefusal.pageChanged }
            if !editor.hasMarkedText(), (editor.undoManager?.groupingLevel ?? 0) == 0 { return }
            guard clock.now < deadline else { throw NotesEditorEditRefusal.ownerComposing }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    /// Checks replacements against the open editor of `id` without changing it.
    func validateEditorReplacements(_ id: UUID, _ replacements: [MarkdownTextReplacement], expectedText: String) throws {
        let editor = try programmaticEditor(for: id)
        do { try editor.validateMarkdownReplacements(replacements, expectedText: expectedText) }
        catch let refusal as MarkdownProgrammaticEditRefusal { throw NotesEditorEditRefusal.engine(refusal) }
    }
    /// Replaces ranges in the open editor of `id` as one undo step, keeping the
    /// owner's undo history. The edit marks the page dirty like any native edit;
    /// whether to save now is the caller's decision. Synchronous on MainActor.
    func applyEditorReplacements(_ id: UUID, _ replacements: [MarkdownTextReplacement], expectedText: String,
                                 actionName: String) throws {
        let editor = try programmaticEditor(for: id)
        do { try editor.applyMarkdownReplacements(replacements, expectedText: expectedText, actionName: actionName) }
        catch let refusal as MarkdownProgrammaticEditRefusal { throw NotesEditorEditRefusal.engine(refusal) }
    }
    private func programmaticEditor(for id: UUID) throws -> NSTextView {
        guard let current = page, current.id == id, let editor = textView, ownsEditor(editor, page: current),
              !identityTransactionActive else { throw NotesEditorEditRefusal.editorUnavailable }
        // A queued agent append makes the logical text differ from the native one.
        guard pendingAppends.isEmpty else { throw NotesEditorEditRefusal.engine(.textChanged) }
        return editor
    }

    func isAttached(to editor: NSTextView, owner: UUID, id: UUID, document: UUID) -> Bool {
        isCurrentPage(owner: owner, id: id, document: document) && editorOwner == owner
            && editorID == id && editorDocument == document && textView === editor
    }
    @discardableResult func attach(_ editor: NSTextView, owner: UUID, id: UUID, document: UUID) throws -> Bool {
        guard canAttach(owner: owner, id: id, document: document) else { return false }
        if isAttached(to: editor, owner: owner, id: id, document: document) { return true }
        guard textView == nil else { return false }
        // Before admission the view cannot accept input. Re-read the model's
        // current id/text rather than trusting an earlier SwiftUI binding copy.
        let kind = page?.kind ?? .notes
        guard let text = try storedText(kind, id: id) else {
            if let current = page { markDocumentDeleted(current) }
            return false
        }
        guard canAttach(owner: owner, id: id, document: document) else { return false }
        if editor.string != text {
            editor.string = text
            editor.undoManager?.removeAllActions()
            editor.didChangeText()
        }
        observeEditor(editor, owner: owner, id: id, document: document, kind: kind)
        return true
    }
    private func observeEditor(_ editor: NSTextView, owner: UUID, id: UUID, document: UUID, kind: NotesTextKind) {
        editorID = id; editorKind = kind
        cardID = kind == .notes ? id : nil; documentID = kind == .document ? id : nil
        editorOwner = owner; editorDocument = document; buffer = editor.string; textView = editor
        refreshEditorResolution()
        storageObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
            object: editor.textStorage, queue: .main) { [weak self, weak editor] notification in
                MainActor.assumeIsolated {
                    guard let self, let editor,
                          self.isAttached(to: editor, owner: owner, id: id, document: document),
                          let storage = notification.object as? NSTextStorage,
                          storage.editedMask.contains(.editedCharacters) else { return }
                    self.buffer = storage.string
                    self.revision &+= 1
                    if !self.isDirty { self.isDirty = true }
                    self.onTypingActivity?()
                    self.scheduleAutosave(owner: owner, id: id, document: document)
                }
            }
    }
    /// Validate the shortcut at attachment and after identity commits, rather
    /// than consulting SQLite on every append. Missing cards still return notFound.
    private func refreshEditorResolution() {
        guard let id = cardID else { editorCardIsResolved = false; return }
        editorCardIsResolved = (try? database.writer.read { try MeetingCardResolver.resolve(id, in: $0).id }) == id
    }
    private func scheduleAutosave(owner: UUID, id: UUID, document: UUID) {
        cancelDebounce?()
        let save: @MainActor () -> Void = { [weak self] in
            guard let self, self.isCurrentPage(owner: owner, id: id, document: document) else { return }
            self.autosave()
        }
        cancelDebounce = schedule(0.5, save)
        if cancelDeadline == nil { cancelDeadline = schedule(1, save) }
    }
    /// Flush is synchronous: navigation, termination and deletion drain the same DB queue.
    public func flush() throws {
        // Attempt every buffer even when another owner fails. A failed boundary
        // still throws, but termination must not discard independently savable text.
        var failure: Error?
        for (_, callback) in flushSubscribers {
            do { try callback() } catch { if failure == nil { failure = error } }
        }
        do { try flushEditorBody() } catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }
    private func flushEditorBody() throws {
        guard !editorTextHeldByEdit, isDirty || !pendingAppends.isEmpty, let id = editorID, let owner = editorOwner, let document = editorDocument,
              isCurrentPage(owner: owner, id: id, document: document) else { return }
        let text = effectiveEditorText(), kind = editorKind
        writeGeneration = UUID() // A later synchronous flush supersedes pending completions.
        do {
            try write(text, kind: kind, for: id)
            buffer = textView?.string ?? buffer; isDirty = false; error = nil; cancelTimers()
        } catch DocumentError.notFound where kind == .document {
            // UPDATE only: a deleted document is never recreated. Its page says so.
            if let current = page { markDocumentDeleted(current) }
        } catch { self.error = error.localizedDescription; throw error }
    }
    /// Capture native text on MainActor; SQLite serializes the write off the input path.
    /// Synchronous flush/delete enqueue behind this same writer, preserving their order.
    func autosave() {
        cancelTimers()
        guard !editorTextHeldByEdit, isDirty || !pendingAppends.isEmpty, let id = editorID, let owner = editorOwner, let document = editorDocument,
              isCurrentPage(owner: owner, id: id, document: document) else { return }
        let text = effectiveEditorText(), version = revision, kind = editorKind
        let date = now(), generation = UUID(), agentRevision = agentDocumentRevisions[id]
        writeGeneration = generation
        database.writer.asyncWrite({ db in
            try Self.persist(text, kind: kind, for: id, at: date, agentRevision: agentRevision, in: db)
        }, completion: { [weak self] _, result in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentPage(owner: owner, id: id, document: document),
                      self.editorOwner == owner, self.writeGeneration == generation else { return }
                switch result {
                case .success:
                    self.error = nil
                    if self.revision == version { self.buffer = self.textView?.string ?? self.buffer; self.isDirty = false }
                case .failure(DocumentError.notFound) where kind == .document:
                    if let current = self.page { self.markDocumentDeleted(current) }
                case .failure(let error): self.error = error.localizedDescription
                }
            }
        })
    }
    public func closeEditor() throws {
        try flush()
        detachEditor()
        page = nil
    }
    func saveReportingError() {
        do { try flush() } catch { self.error = error.localizedDescription }
    }
    func closeReportingError(for id: UUID? = nil) {
        guard id == nil || page?.id == id else { return }
        do { try closeEditor() } catch { self.error = error.localizedDescription }
    }
    /// Invalidate before DELETE so an already scheduled save cannot resurrect the row.
    public func delete(_ note: NoteRecord, at date: Date = Date()) async throws {
        try await database.delete(note, at: date)
    }
    public func deleteLocalData() async throws { try await database.deleteLocalData() }
    func editorMatches(_ note: NoteRecord) throws -> Bool { page?.id == note.id }
    func deleting(closesEditor: Bool, operation: () async throws -> Void) async throws {
        let snapshot = page, editor = textView, wasDirty = isDirty, queued = pendingAppends
        let wasEditable = editor?.isEditable ?? false
        // Preserve pending text while its owner is still current. The following
        // DELETE is ordered after this flush; rollback never needs a stale write.
        if closesEditor { try flush() }
        beginTransaction()
        editor?.isEditable = false
        if closesEditor, let snapshot, isCurrentPage(owner: snapshot.owner, id: snapshot.id, document: snapshot.document) {
            detachEditor()
            var next = snapshot; next.state = .deleting(snapshot.editorText ?? ""); page = next
        }
        defer {
            endTransaction()
            if let snapshot, ownsEditor(editor, page: snapshot) { editor?.isEditable = wasEditable }
        }
        do { try await operation() }
        catch {
            if closesEditor, let snapshot,
               isCurrentPage(owner: snapshot.owner, id: snapshot.id, document: snapshot.document),
               let current = page, case .deleting = current.state {
                var next = snapshot; next.state = .ready(editor?.string ?? snapshot.editorText ?? ""); page = next
                if let editor {
                    detachEditor()
                    observeEditor(editor, owner: snapshot.owner, id: snapshot.id, document: snapshot.document, kind: snapshot.kind)
                    pendingAppends = queued
                    scheduleAppendPoll()
                    isDirty = wasDirty
                    if wasDirty { scheduleAutosave(owner: snapshot.owner, id: snapshot.id, document: snapshot.document) }
                }
                self.error = error.localizedDescription
            }
            throw error
        }
    }
    private func detachEditor() {
        writeGeneration = UUID()
        cancelTimers()
        cancelAppendPoll?(); cancelAppendPoll = nil; pendingAppends.removeAll()
        textView?.isEditable = false
        if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) }
        storageObserver = nil; textView = nil; editorOwner = nil; editorDocument = nil
        editorID = nil; editorKind = .notes; cardID = nil; documentID = nil
        editorCardIsResolved = false; buffer = ""; isDirty = false
    }
    private func cancelTimers() {
        cancelDebounce?(); cancelDeadline?(); cancelDebounce = nil; cancelDeadline = nil
    }
    private func write(_ body: String, for id: UUID) throws {
        try write(body, kind: .notes, for: id)
    }
    private func write(_ body: String, kind: NotesTextKind, for id: UUID, at explicitDate: Date? = nil) throws {
        let date = explicitDate ?? now(), agentRevision = agentDocumentRevisions[id]
        try database.writer.write { try Self.persist(body, kind: kind, for: id, at: date, agentRevision: agentRevision, in: $0) }
    }
    /// The owner's own text: document versions are throttled (see VersionPolicy).
    fileprivate nonisolated static func persist(_ body: String, kind: NotesTextKind, for id: UUID, at date: Date, agentRevision: Int64?,
                                            in db: Database) throws {
        switch kind {
        case .notes: try store(body, for: id, updatedAt: AppDatabase.timestamp(date), in: db)
        case .document: _ = try AppDatabase.saveDocumentBody(id, body: body, at: date, versions: .throttled(agentRevision: agentRevision), in: db)
        }
    }
    /// The last revision an agent wrote per document, kept as a version when the owner replaces it.
    @ObservationIgnored private var agentDocumentRevisions: [UUID: Int64] = [:]
    /// The document page stays mounted and says the document was deleted.
    private func markDocumentDeleted(_ snapshot: NotesPage) {
        guard snapshot.kind == .document, isCurrentPage(owner: snapshot.owner, id: snapshot.id) else { return }
        if textView != nil, editorID == snapshot.id, editorKind == .document { detachEditor() }
        guard var current = page else { return }
        current.state = .deleted; page = current
    }

    // MARK: Documents (owner actions, serialized with identity changes and agent writes)

    /// Removes the document from one card. Returns true when that was its last
    /// card and the document was deleted with it.
    @discardableResult
    func removeDocument(_ id: UUID, fromCard card: UUID) async throws -> Bool {
        await acquireCardWrite()
        defer { releaseCardWrite() }
        let deleted = try database.detachDocument(id, fromCard: card)
        if deleted, let current = page, current.kind == .document, current.id == id { markDocumentDeleted(current) }
        return deleted
    }
    /// Deletes the document from every card. An open page saves first, then says it was deleted.
    func deleteDocument(_ id: UUID) async throws {
        await acquireCardWrite()
        defer { releaseCardWrite() }
        if let current = page, current.kind == .document, current.id == id { saveReportingError() }
        try database.deleteDocument(id)
        if let current = page, current.kind == .document, current.id == id { markDocumentDeleted(current) }
    }

    // MARK: Agent document writes

    static let agentEditActionName = "Agent Edit"
    /// How long an agent body edit waits for the owner's IME composition (below the 60 s socket budget).
    @ObservationIgnored var agentInputPauseTimeout: TimeInterval = 10
    /// Tests only: runs between the database commit and the editor replacement.
    @ObservationIgnored var afterAgentDocumentCommit: (() -> Void)?

    /// save_document. Serialized with identity changes, appends and owner document
    /// actions. A body change of the open document first waits for the owner's
    /// input pause (IME, current event), then runs synchronously: the owner's
    /// unsaved text is saved, the save is checked and committed in one transaction,
    /// and the same replacements go into the editor as one undo step, which is
    /// then marked saved at the new revision. `live` are calendar events missing
    /// from the database that the request references.
    func saveAgentDocument(_ save: DocumentSave, live: [CalendarMeeting], timeZone: TimeZone) async throws -> (document: MeetingDocument, created: Bool) {
        await acquireCardWrite()
        defer { releaseCardWrite() }
        try Task.checkCancellation()
        let date = now()
        guard let id = save.id else {
            guard let meeting = save.meeting else { throw CardReadError.invalid("Pass meeting: an id or exact meeting title.") }
            var body = ""
            if case .content(let content) = save.body { body = content }
            let created = try database.createDocument(meeting: meeting, title: save.title ?? "", body: body, icon: save.icon,
                                                      materializing: live.first, timeZone: timeZone, at: date)
            return (created, true)
        }
        if save.body != .unchanged, openDocumentEditor(id) != nil {
            do { try await waitForEditorInputPause(id, timeout: agentInputPauseTimeout) }
            catch NotesEditorEditRefusal.ownerComposing { throw DocumentEditError.editing }
            catch is NotesEditorEditRefusal { } // The page closed meanwhile: the database owns the text.
        }
        // Synchronous from here to the end: no owner input can come in between.
        let color = database.profileColor()
        if let open = openDocumentEditor(id) {
            return (try saveIntoOpenDocument(save, page: open.page, editor: open.editor, live: live, profileColor: color, timeZone: timeZone, at: date), false)
        }
        let saved = try commitStoredDocumentSave(save, live: live, profileColor: color, timeZone: timeZone, at: date)
        agentDocumentRevisions[saved.id] = saved.revision
        // A mounted page whose editor is not attached yet re-reads on attach; keep its text current.
        if var current = page, current.kind == .document, current.id == id, case .ready = current.state {
            current.state = .ready(saved.body); page = current
        }
        return (saved, false)
    }
    /// Synchronous on MainActor: a page opening meanwhile cannot read the old body.
    private func commitStoredDocumentSave(_ save: DocumentSave, live: [CalendarMeeting], profileColor: NoteTileColor,
                                          timeZone: TimeZone, at date: Date) throws -> MeetingDocument {
        try database.writer.write { db in
            try AppDatabase.commitDocumentSave(save, plan: try AppDatabase.planDocumentSave(save, in: db), live: live,
                                                profileColor: profileColor, timeZone: timeZone, at: date, in: db)
        }
    }
    private func openDocumentEditor(_ id: UUID) -> (page: NotesPage, editor: NSTextView)? {
        guard let current = page, current.kind == .document, current.id == id, let editor = textView,
              ownsEditor(editor, page: current), !identityTransactionActive else { return nil }
        return (current, editor)
    }
    private func saveIntoOpenDocument(_ save: DocumentSave, page current: NotesPage, editor: NSTextView, live: [CalendarMeeting],
                                      profileColor: NoteTileColor, timeZone: TimeZone, at date: Date) throws -> MeetingDocument {
        guard let id = save.id else { throw DocumentError.notFound }
        // The owner's unsaved input becomes the stored body first (its own revision),
        // so the agent's revision check sees it. A deleted document detaches here.
        try flushEditorBody()
        guard ownsEditor(editor, page: current) else {
            return try commitStoredDocumentSave(save, live: live, profileColor: profileColor, timeZone: timeZone, at: date)
        }
        let text = editor.string
        if try storedText(.document, id: id) != text { try write(text, kind: .document, for: id) }
        let plan = try database.writer.read { try AppDatabase.planDocumentSave(save, in: $0) }
        if let change = plan.change {
            do { try validateEditorReplacements(id, change.replacements, expectedText: text) }
            catch { throw DocumentEditError.editing }
        }
        let saved = try database.writer.write { db in
            try AppDatabase.commitDocumentSave(save, plan: plan, live: live, profileColor: profileColor, timeZone: timeZone, at: date, in: db)
        }
        agentDocumentRevisions[saved.id] = saved.revision
        guard let change = plan.change else { return saved }
        afterAgentDocumentCommit?()
        do {
            try applyEditorReplacements(id, change.replacements, expectedText: text, actionName: Self.agentEditActionName)
            guard editor.string == saved.body else { throw NotesEditorEditRefusal.engine(.textChanged) }
            // The editor now shows exactly the committed body: nothing left to autosave.
            writeGeneration = UUID(); cancelTimers()
            buffer = editor.string; isDirty = false; error = nil
        } catch {
            // Not expected after validation. The database already has the agent's
            // text: re-read the page and drop this document's undo history.
            reloadDocumentPage(current, editor: editor)
        }
        return saved
    }
    private func reloadDocumentPage(_ current: NotesPage, editor: NSTextView) {
        editor.undoManager?.removeAllActions()
        if ownsEditor(editor, page: current) { detachEditor() }
        guard isCurrentPage(owner: current.owner, id: current.id, document: current.document) else { return }
        var next = current; next.document = UUID(); next.state = .loading; page = next
        loadPage(owner: current.owner)
    }
    private nonisolated static func store(_ body: String, for id: UUID, updatedAt: String, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO noteBodies (id, body, updatedAt) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET body = excluded.body, updatedAt = excluded.updatedAt
            """, arguments: [id.uuidString, body, updatedAt])
    }
    var isEditorFocused: Bool {
        guard let textView, let window = textView.window else { return false }
        return !identityTransactionActive && textView.isEditable && window.firstResponder === textView && window.isKeyWindow
    }
    @discardableResult func format(_ action: NotesFormatAction) -> Bool {
        guard isEditorFocused else { return false }
        formatBus.send(action)
        return true
    }
}
