import Foundation
import GRDB

/// The app's Promises store: observes `MeetDatabase` and writes owner
/// edits through the same write layer the agent socket uses, so an agent change
/// reaches an open promise through observation. Meeting chips come from stored cards;
/// a live calendar event that is not stored yet comes from the Meetings feed and is
/// stored by the write that puts a promise on it.
@MainActor public final class DatabasePromisesStore: PromisesStore {
    /// Promise rows, links and statuses: what the list, pickers and Settings read.
    /// History is read per promise (`events`) and meeting chips come from the window's
    /// resolved cards (`card`), so a feed write never refetches the promises.
    struct Snapshot: Equatable {
        var records: [PromiseRecord] = []
        var links: [UUID: [PromiseLink]] = [:]
        var statuses: [PromiseStatus] = PromiseStatus.defaults
        var counts: [String: Int] = [:]
        /// What an open promise's history shows besides its own row: cut quote states and the
        /// meeting, time and text length of proofs and mentions. A trim, restore or erasure of
        /// another meeting changes only these, and must still refresh the cached history.
        var quotes: [String: String] = [:]
    }

    private let database: AppDatabase
    private let feed: @MainActor () -> [NoteFeedItem]
    private let card: @MainActor (UUID) -> MeetingCard?
    private let feedItem: @MainActor (UUID) -> NoteFeedItem?
    private let now: () -> Date
    private var snapshot = Snapshot()
    private var promises: [UUID: Promise] = [:]
    /// History by promise: read on first use, dropped on every change of the store.
    private var history: [UUID: [PromiseEvent]] = [:]
    private var observation: AnyDatabaseCancellable?
    public private(set) var observationError: String?
    /// The first value arrived (in the app it is fetched off the main thread).
    public private(set) var isLoaded = false
    public var onChange: (() -> Void)?
    public var onCommentsChange: (() -> Void)?
    /// Watched promises: their comments, one narrow observation each, and how many views watch.
    private var commentRows: [UUID: [PromiseComment]] = [:]
    private var commentWatches: [UUID: (count: Int, observation: AnyDatabaseCancellable)] = [:]

    /// `card`: a stored card by id; the app passes `MeetModel`'s resolved cards. Without
    /// it (tests, previews) a chip reads its card from the database. `feedItem`: a feed
    /// card by id (the app looks it up in the feed's index); without it the feed is scanned.
    public init(database: AppDatabase, feed: @escaping @MainActor () -> [NoteFeedItem] = { [] },
                card: (@MainActor (UUID) -> MeetingCard?)? = nil, feedItem: (@MainActor (UUID) -> NoteFeedItem?)? = nil,
                now: @escaping () -> Date = Date.init) {
        self.database = database; self.feed = feed; self.now = now
        self.card = card ?? { [database] id in try? database.writer.read { db in try MeetingCardResolver.resolve(id, in: db) } }
        self.feedItem = feedItem ?? { id in feed().first { $0.id == id } }
        observe()
    }
    /// Starts the stopped observation again.
    public func retryObservation() {
        observationError = nil
        observe()
    }
    private func observe() {
        observation = ObservedRegion.observation(ObservedRegion.promisesStore) { db in try Self.fetch(db) }.removeDuplicates()
            .startOffMain(in: database, onError: { [weak self] error in
                self?.observationError = error.localizedDescription
                self?.onChange?()
            }, onChange: { [weak self] value in self?.receive(value) })
    }

    nonisolated static func fetch(_ db: Database) throws -> Snapshot {
        var snapshot = Snapshot()
        snapshot.records = try Row.fetchAll(db, sql: AppDatabase.promiseSelect).compactMap(AppDatabase.promiseRecord)
        snapshot.statuses = try AppDatabase.promiseStatuses(in: db)
        for record in snapshot.records { snapshot.counts[record.status.id, default: 0] += 1 }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM promiseLinks ORDER BY createdAt, rowid") {
            guard let id = UUID(uuidString: row["id"]), let promiseID = UUID(uuidString: row["promiseID"]) else { continue }
            snapshot.links[promiseID, default: []].append(PromiseLink(id: id, promiseID: promiseID, url: row["url"], urlKey: row["urlKey"],
                                                                       title: row["title"], createdAt: row["createdAt"]))
        }
        if try db.tableExists("recordingCutQuotes") {
            for row in try Row.fetchAll(db, sql: "SELECT ownerKind, ownerID, state, restoreUntil, deletedAt, sourceTitle FROM recordingCutQuotes") {
                let restore = (row["restoreUntil"] as Double?).map { String($0) } ?? ""
                snapshot.quotes["cut:\(row["ownerKind"] as String):\(row["ownerID"] as String)"] =
                    "\(row["state"] as String)|\(restore)|\(row["deletedAt"] as String? ?? "")|\(row["sourceTitle"] as String)"
            }
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT id, cardID, quoteAt, length(quote) AS length FROM promiseEvents WHERE kind IN ('proof', 'mention')
            """) {
            snapshot.quotes["event:\(row["id"] as Int64)"] =
                "\(row["cardID"] as String? ?? "")|\((row["quoteAt"] as Int?).map(String.init) ?? "")|\(row["length"] as Int)"
        }
        return snapshot
    }
    private func receive(_ value: Snapshot) {
        observationError = nil
        isLoaded = true
        snapshot = value
        promises = Dictionary(uniqueKeysWithValues: value.records.map { ($0.id, Promise(record: $0)) })
        history = [:]
        partyIndex = nil
        onChange?()
    }
    /// The window's cards changed (a title, an icon, a new recording): chips re-render.
    func cardsChanged() { onChange?() }
    /// Promises by person id and, for name-only ones, by normalized name: built once per
    /// database change, so a person page reads its promises without a pass over all of them.
    private struct PartyIndex {
        var byPerson: [UUID: [Promise]] = [:]
        var byName: [String: [Promise]] = [:]
    }
    private var partyIndex: PartyIndex?
    private func index() -> PartyIndex {
        if let partyIndex { return partyIndex }
        var built = PartyIndex()
        for promise in promises.values {
            if let id = promise.personID { built.byPerson[id, default: []].append(promise) }
            else { built.byName[PromisePartyMatch(personID: nil, name: promise.personName).name, default: []].append(promise) }
        }
        partyIndex = built
        return built
    }

    // MARK: Reads

    public func allPromises() -> [Promise] { Array(promises.values) }
    public func promise(id: UUID) -> Promise? { promises[id] }
    public func promises(for party: PromisePartyMatch) -> [Promise] {
        let index = index()
        let named = party.name.isEmpty ? [] : index.byName[party.name] ?? []
        return (party.personID.flatMap { index.byPerson[$0] } ?? []) + named
    }
    public func links(promiseID: UUID) -> [PromiseLink] { snapshot.links[promiseID] ?? [] }
    /// One indexed read per opened promise; the next change of the store reads it again.
    public func events(promiseID: UUID) -> [PromiseEvent] {
        if let cached = history[promiseID] { return cached }
        let rows = (try? database.promiseEvents(promiseID)) ?? []
        history[promiseID] = rows
        return rows
    }
    public func meeting(cardID: UUID) -> PromiseMeeting? {
        (card(cardID) ?? feedItem(cardID)).map(PromiseMeeting.init(card:))
    }
    /// Meetings of the feed that have started (stored recordings and calendar events), newest first.
    public func recentMeetings(limit: Int) -> [PromiseMeeting] {
        let current = now()
        return Array(feed().filter { $0.date <= current }.sorted { $0.date > $1.date }.prefix(limit).map(PromiseMeeting.init(card:)))
    }
    public func anchor(cardID: UUID, at seconds: Int, quote: String) -> PromiseAnchor? {
        try? database.promiseAnchor(cardID: cardID, at: seconds, quote: quote)
    }

    // MARK: Owner writes

    @discardableResult public func create(_ draft: PromiseDraft) throws -> Promise {
        guard !draft.trimmedTitle.isEmpty else { throw PromisesStoreError.emptyTitle }
        guard !draft.trimmedPerson.isEmpty else { throw PromisesStoreError.missingPerson }
        let record = try owner { try database.createPromise(draft, materializing: live(draft.cardID)).promise }
        let promise = Promise(record: record)
        promises[promise.id] = promise
        partyIndex = nil
        return promise
    }
    public func apply(_ edit: PromiseEdit, to promiseID: UUID) throws {
        var changes = PromiseChanges()
        var live: CalendarMeeting?
        switch edit {
        case .status(let status):
            let record = try owner { try database.setPromiseStatus(promiseID, status) }
            // The owner's own change shows at once; the observation confirms it off the main thread.
            promises[promiseID] = Promise(record: record)
            history[promiseID] = nil
            partyIndex = nil
            return
        case .title(let value):
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PromisesStoreError.emptyTitle }
            changes.title = value
        case .description(let value): changes.description = value ?? ""
        case .direction(let value): changes.direction = value
        case .person(let id, let name):
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PromisesStoreError.missingPerson }
            changes.party = PromiseParty(personID: id, name: name)
        case .due(let date, let text):
            changes.dueDate = date ?? ""
            changes.dueText = date == nil ? "" : (text ?? "")
        case .meeting(let id):
            changes.meeting = id.map { .set($0) } ?? .clear
            live = self.live(id)
        }
        _ = try owner { try database.updatePromise(promiseID, changes, materializing: live) }
    }
    public func addLink(url: String, title: String?, to promiseID: UUID) throws {
        let added = try owner { try database.addPromiseLink(promiseID, url: url, title: title ?? "") }
        if !added.created { throw PromisesStoreError.duplicateLink }
    }
    public func removeLink(id: UUID, from promiseID: UUID) throws {
        try owner { try database.removePromiseLink(id) }
    }
    public func reopen(_ promiseID: UUID) throws {
        _ = try owner { try database.reopenPromise(promiseID) }
    }

    // MARK: Statuses (Settings › Promise statuses)

    public func allStatuses() -> [PromiseStatus] { snapshot.statuses }
    public func statusCounts() -> [String: Int] { snapshot.counts }
    @discardableResult public func addStatus(stage: PromiseStage) throws -> PromiseStatus {
        let status = try owner { try database.addPromiseStatus(stage: stage) }
        refreshStatuses()
        return status
    }
    public func updateStatus(_ id: String, name: String?, color: String?, description: String?) throws {
        _ = try owner { try database.updatePromiseStatus(id, name: name, color: color, description: description) }
        refreshStatuses()
    }
    public func setDefaultStatus(_ id: String) throws {
        try owner { try database.setDefaultPromiseStatus(id) }
        refreshStatuses()
    }
    public func moveStatus(_ id: String, to index: Int) throws {
        try owner { try database.movePromiseStatus(id, to: index) }
        refreshStatuses()
    }
    public func deleteStatus(_ id: String, movingTo replacement: String) throws {
        try owner { try database.deletePromiseStatus(id, movingTo: replacement) }
        refreshStatuses()
    }
    /// The owner's own status write shows at once; the observation confirms it right after.
    private func refreshStatuses() {
        guard let statuses = try? database.promiseStatuses() else { return }
        snapshot.statuses = statuses
        let byID = Dictionary(statuses.map { ($0.id, $0) }) { first, _ in first }
        promises = promises.mapValues { promise in
            var promise = promise
            if let status = byID[promise.status.id] { promise.status = status }
            return promise
        }
        partyIndex = nil
        onChange?()
    }

    // MARK: Comments

    public func comments(promiseID: UUID) -> [PromiseComment] { commentRows[promiseID] ?? [] }
    public func watchComments(promiseID: UUID) {
        if let watch = commentWatches[promiseID] { commentWatches[promiseID] = (watch.count + 1, watch.observation); return }
        // Only this promise's rows; the first fetch is immediate, later ones run off the main thread.
        let observation = database.observePromiseComments(promiseID, onError: { [weak self] error in
            self?.observationError = error.localizedDescription
            self?.onCommentsChange?()
        }, onChange: { [weak self] rows in
            guard let self else { return }
            self.commentRows[promiseID] = rows
            self.onCommentsChange?()
        })
        commentWatches[promiseID] = (1, observation)
    }
    public func unwatchComments(promiseID: UUID) {
        guard let watch = commentWatches[promiseID] else { return }
        if watch.count > 1 { commentWatches[promiseID] = (watch.count - 1, watch.observation); return }
        watch.observation.cancel()
        commentWatches[promiseID] = nil
        commentRows[promiseID] = nil
    }
    @discardableResult public func addComment(_ body: String, to promiseID: UUID, replyTo: UUID?) throws -> PromiseComment {
        guard PromisesStoreError.commentBody(body) != nil else { throw PromisesStoreError.emptyComment }
        let comment = try owner { try database.addPromiseComment(promiseID, body: body, replyTo: replyTo) }
        refreshComments(promiseID)
        return comment
    }
    public func editComment(id: UUID, body: String) throws {
        guard PromisesStoreError.commentBody(body) != nil else { throw PromisesStoreError.emptyComment }
        let comment = try owner { try database.editPromiseComment(id, body: body) }
        refreshComments(comment.promiseID)
    }
    public func deleteComment(id: UUID) throws {
        let promiseID = commentRows.first { $0.value.contains { $0.id == id } }?.key
        try owner { try database.deletePromiseComment(id) }
        if let promiseID { refreshComments(promiseID) }
    }
    public func deleteCommentRestorably(id: UUID) throws -> UndoRestore? {
        let promiseID = commentRows.first { $0.value.contains { $0.id == id } }?.key
        let restore = try owner { try database.deletePromiseCommentRestorably(id) }
        if let promiseID { refreshComments(promiseID) }
        return { [weak self] in
            try restore()
            if let promiseID { self?.refreshComments(promiseID) }
        }
    }
    /// The owner's own write shows at once; the observation confirms it right after.
    private func refreshComments(_ promiseID: UUID) {
        guard commentWatches[promiseID] != nil, let rows = try? database.promiseComments(promiseID) else { return }
        commentRows[promiseID] = rows
        onCommentsChange?()
    }

    /// A live calendar event of the feed, for a card that may not be stored yet.
    private func live(_ cardID: UUID?) -> CalendarMeeting? {
        guard let cardID, card(cardID) == nil else { return nil }
        return feedItem(cardID).flatMap { $0.recording == nil ? $0.meeting : nil }
    }
    /// A refused value, named by its field: the store's message is written for agents.
    static func invalidMessage(_ raw: String) -> String {
        let field = raw.split(separator: " ").first.map(String.init) ?? ""
        if raw.contains("control character") { return "Remove the special characters from the text." }
        switch field {
        case "title": return raw.contains("blank") ? "A promise needs a title." : "Keep the title to one line of at most \(PromiseLimit.text) characters."
        case "description": return "Keep the description to at most \(PromiseLimit.description) characters."
        case "personName": return "Keep the person's name to one line of at most \(PromiseLimit.text) characters."
        case "dueText": return "Keep the due date note to one line of at most \(PromiseLimit.text) characters."
        case "urlTitle": return "Keep the link title to one line of at most \(PromiseLimit.text) characters."
        case "reason": return "Keep the reason to one line of at most \(PromiseLimit.reason) characters."
        default: return "Not saved. Check the text and try again."
        }
    }
    /// PromiseError messages are written for agents (field names); the owner reads English.
    private func owner<Value>(_ write: () throws -> Value) throws -> Value {
        do { return try write() }
        catch PromiseError.notFound { throw PromisesStoreError.promiseNotFound }
        catch PersonError.notFound { throw PromisesStoreError.rejected("This person no longer exists. Choose another person or type a name.") }
        catch CardReadError.notFound { throw PromisesStoreError.rejected("This meeting is no longer in Since. Choose another meeting.") }
        catch PromiseError.invalid(let raw) { throw PromisesStoreError.rejected(Self.invalidMessage(raw)) }
        // AgentInput: control or invisible characters (agent wording never reaches the owner).
        catch CardReadError.invalid(let raw) { throw PromisesStoreError.rejected(Self.invalidMessage(raw)) }
        catch let error as NoteLinkError { throw PromisesStoreError.rejected(NoteLinkEditor.message(for: error)) }
        catch PromiseCommentError.notFound { throw PromisesStoreError.commentNotFound }
        catch PromiseCommentError.notOwn { throw PromisesStoreError.rejected("Only your own comments can be edited.") }
        catch PromiseCommentError.invalid { throw PromisesStoreError.rejected("Not saved: a comment is at most \(PromiseCommentLimit.body) characters.") }
        catch let error as PromiseStatusError { throw PromisesStoreError.rejected(error.localizedDescription) }
    }
}

extension PromiseMeeting {
    init(card: MeetingCard) {
        self.init(id: card.id, title: card.title, date: card.date, icon: card.icon, tileColor: card.tileColor)
    }
}
