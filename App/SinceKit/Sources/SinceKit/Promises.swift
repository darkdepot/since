import Observation
import Foundation

// Promises: the screen layer. Fields mirror the
// `promises`, `promiseLinks` and `promiseEvents` tables of `v12-promises`, so a
// `DatabasePromisesStore` can replace `InMemoryPromisesStore` without screen changes.
// The screens only talk to `PromisesModel`.

// The stored models (`PromiseStatus`, `PromiseDirection`, `PromiseLink`, `PromiseEvent`,
// `PromiseDraft`, `PromiseTab`) live in PromisesDatabase.swift; this file adds what the
// screens need on top of them.

extension PromiseDirection: Identifiable {
    public var id: String { rawValue }
}

extension PromiseTab: Identifiable {
    public var id: String { rawValue }
    /// The list's direction tabs: status has its own filter.
    public static let directions: [PromiseTab] = [.all, .owe, .owed]
}

/// The list's status filter, separate from direction: open by default, closed
/// (done and canceled) on request, as Linear hides completed issues.
public enum PromiseStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case open, closed
    public var id: String { rawValue }
    public var title: String { self == .open ? "Open" : "Closed" }
}

/// A promise as the screens read it: empty text is nil, times are dates. `personName` is always set.
public struct Promise: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var description: String?
    public var status: PromiseStatus
    public var direction: PromiseDirection
    /// A person card; nil when the other side is only a name (or the person was deleted).
    public var personID: UUID?
    public var personName: String
    /// Calendar day `yyyy-MM-dd`.
    public var dueDate: String?
    /// The words that set the date, e.g. "by Friday".
    public var dueText: String?
    /// Meeting card (recording or calendar meeting id).
    public var cardID: UUID?
    public var quote: String?
    /// Seconds from the start of the recording.
    public var quoteAt: Int?
    public var quoteSpeaker: String?
    public var quoteState: PromiseQuoteState
    public var closedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), title: String, description: String? = nil, status: PromiseStatus = .todo,
                direction: PromiseDirection, personID: UUID? = nil, personName: String, dueDate: String? = nil,
                dueText: String? = nil, cardID: UUID? = nil, quote: String? = nil, quoteAt: Int? = nil,
                quoteSpeaker: String? = nil, quoteState: PromiseQuoteState = .visible, closedAt: Date? = nil,
                createdAt: Date, updatedAt: Date? = nil) {
        self.id = id; self.title = title; self.description = Person.clean(description); self.status = status
        self.direction = direction; self.personID = personID; self.personName = personName
        self.dueDate = Person.clean(dueDate); self.dueText = Person.clean(dueText); self.cardID = cardID
        self.quote = Person.clean(quote); self.quoteAt = quoteAt; self.quoteSpeaker = Person.clean(quoteSpeaker)
        self.quoteState = quoteState; self.closedAt = closedAt; self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
    /// A stored row.
    public init(record: PromiseRecord) {
        self.init(id: record.id, title: record.title, description: record.description, status: record.status,
                  direction: record.direction, personID: record.personID, personName: record.personName,
                  dueDate: record.dueDate, dueText: record.dueText, cardID: record.cardID, quote: record.quote,
                  quoteAt: record.quoteAt, quoteSpeaker: record.quoteSpeaker, quoteState: record.quoteState,
                  closedAt: record.closedAt.flatMap(PlaudTime.parseUTC), createdAt: PlaudTime.parseUTC(record.createdAt) ?? .distantPast,
                  updatedAt: PlaudTime.parseUTC(record.updatedAt))
    }
}

extension PromiseLink {
    /// A link before it is stored (previews, the in-memory store, the composer chip).
    public init(promiseID: UUID, url: String, title: String? = nil, createdAt: Date = Date()) {
        self.init(id: UUID(), promiseID: promiseID, url: url,
                  urlKey: (try? NormalizedNoteLink.normalize(url).urlKey) ?? url.lowercased(),
                  title: Person.clean(title) ?? "", createdAt: MeetDatabase.timestamp(createdAt))
    }
    /// «ENG-203» from linear.app/<team>/issue/ENG-203/…, nil for other addresses.
    public var linearIdentifier: String? {
        guard let components = URLComponents(string: url), let host = components.host, host.hasSuffix("linear.app") else { return nil }
        let parts = components.path.split(separator: "/")
        guard let index = parts.firstIndex(of: "issue"), parts.indices.contains(index + 1) else { return nil }
        return String(parts[index + 1]).uppercased()
    }
    public var isLinear: Bool { URLComponents(string: url)?.host?.hasSuffix("linear.app") == true }
    /// The typed title, nil when empty.
    public var shownTitle: String? { Person.clean(title) }
}

extension PromiseEvent {
    /// An event before it is stored (previews and the in-memory store); nil text is "".
    public init(id: Int64, promiseID: UUID, kind: PromiseEventKind, agent: String? = nil, field: String? = nil, oldValue: String? = nil,
                newValue: String? = nil, cardID: UUID? = nil, quote: String? = nil, quoteAt: Int? = nil,
                quoteSpeaker: String? = nil, quoteState: PromiseQuoteState = .visible, url: String? = nil, note: String? = nil, createdAt: Date) {
        self.init(id: id, promiseID: promiseID, kind: kind, agent: Person.clean(agent) ?? "", field: field ?? "", oldValue: oldValue ?? "",
                  newValue: newValue ?? "", cardID: cardID, quote: quote ?? "", quoteAt: quoteAt, quoteSpeaker: quoteSpeaker ?? "",
                  quoteState: quoteState, url: url ?? "", note: note ?? "", createdAt: MeetDatabase.timestamp(createdAt))
    }
    /// The agent's name; nil for the owner.
    public var agentName: String? { agent.isEmpty ? nil : agent }
    public var date: Date { PlaudTime.parseUTC(createdAt) ?? .distantPast }
}

extension PromiseDraft {
    /// New promise: the owner creates in any status, the default status (Todo) unless given.
    public init(direction: PromiseDirection = .owe, cardID: UUID? = nil, status: PromiseStatus = .todo) {
        self.init(title: "", status: status, direction: direction, cardID: cardID)
    }
    public var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var trimmedPerson: String { personName.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A promise needs a title and a named person on the other side (trybrief.ai test).
    public var canCreate: Bool { !trimmedTitle.isEmpty && !trimmedPerson.isEmpty }
}

/// A meeting card as promise screens show it (chip, quote card, picker).
public struct PromiseMeeting: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var date: Date
    public var icon: String?
    public var tileColor: NoteTileColor
    public init(id: UUID, title: String, date: Date, icon: String? = nil, tileColor: NoteTileColor = .gray) {
        self.id = id; self.title = title; self.date = date; self.icon = icon; self.tileColor = tileColor
    }
}

/// One owner change; the store records it as an event with an empty agent.
public enum PromiseEdit: Equatable, Sendable {
    case title(String), description(String?), status(PromiseStatus), direction(PromiseDirection)
    case person(id: UUID?, name: String), due(date: String?, text: String?), meeting(UUID?)
}

public enum PromisesStoreError: LocalizedError, Equatable {
    case promiseNotFound, emptyTitle, missingPerson, duplicateLink, rejected(String)
    case commentNotFound, emptyComment
    /// A comment as it is stored: trimmed, at most `PromiseCommentLimit.body`; nil when empty.
    static func commentBody(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(PromiseCommentLimit.body))
    }
    public var errorDescription: String? {
        switch self {
        case .commentNotFound: "This comment no longer exists."
        case .emptyComment: "A comment needs some text."
        case .promiseNotFound: "This promise no longer exists."
        case .emptyTitle: "A promise needs a title."
        case .missingPerson: "Choose who the promise is with."
        case .duplicateLink: "This link is already on the promise."
        case .rejected(let message): message
        }
    }
}

/// Storage boundary for the Promises screens. `DatabasePromisesStore`
/// implements it over `v12-promises`; owner writes go through the app's write layer.
@MainActor public protocol PromisesStore: AnyObject {
    /// Every promise, in no particular order (the model sorts and groups).
    func allPromises() -> [Promise]
    func promise(id: UUID) -> Promise?
    /// One person's promises (the person page's Promises tab), in no particular order.
    func promises(for party: PromisePartyMatch) -> [Promise]
    /// `promiseLinks` of one promise, in the order they were added.
    func links(promiseID: UUID) -> [PromiseLink]
    /// `promiseEvents` of one promise, oldest first.
    func events(promiseID: UUID) -> [PromiseEvent]
    /// Title, date and icon of a meeting card (stored or a live calendar event); nil when the card is gone.
    func meeting(cardID: UUID) -> PromiseMeeting?
    /// Meeting picker: recent cards, newest first.
    func recentMeetings(limit: Int) -> [PromiseMeeting]
    /// The transcript line a promise's quote points at (`PromiseTranscriptIndex.locate`); nil when none.
    func anchor(cardID: UUID, at seconds: Int, quote: String) -> PromiseAnchor?
    /// Owner creation; returns the stored promise.
    @discardableResult func create(_ draft: PromiseDraft) throws -> Promise
    func apply(_ edit: PromiseEdit, to promiseID: UUID) throws
    /// Adds a link (normalized like `noteLinks`); a repeated address throws `duplicateLink`.
    func addLink(url: String, title: String?, to promiseID: UUID) throws
    func removeLink(id: UUID, from promiseID: UUID) throws
    /// Owner «Reopen»: the status before the last close (the default status when there is none).
    func reopen(_ promiseID: UUID) throws
    /// Called after any change, including ones made elsewhere (agent through MCP).
    var onChange: (() -> Void)? { get set }
    /// False until the first value arrives: the list shows nothing rather than its empty state.
    var isLoaded: Bool { get }

    // MARK: Statuses (Settings › Promise statuses)

    /// Every status, deleted ones included (history lines), in display order.
    func allStatuses() -> [PromiseStatus]
    /// Promises in each status id.
    func statusCounts() -> [String: Int]
    /// A status at the end of `stage` with a unique «New status» name.
    @discardableResult func addStatus(stage: PromiseStage) throws -> PromiseStatus
    /// nil leaves a field; "" clears the colour (stage colour) or the description.
    func updateStatus(_ id: String, name: String?, color: String?, description: String?) throws
    func setDefaultStatus(_ id: String) throws
    /// Moves a status to `index` inside its stage.
    func moveStatus(_ id: String, to index: Int) throws
    /// Deletes a status; its promises move to `replacement`.
    func deleteStatus(_ id: String, movingTo replacement: String) throws

    // MARK: Comments

    /// Comments and replies of a watched promise, oldest first (empty until `watchComments`).
    func comments(promiseID: UUID) -> [PromiseComment]
    /// Starts the narrow observation of one promise's comments; calls are counted and
    /// each needs its `unwatchComments`.
    func watchComments(promiseID: UUID)
    func unwatchComments(promiseID: UUID)
    /// Owner comment, or a reply to a top-level comment.
    @discardableResult func addComment(_ body: String, to promiseID: UUID, replyTo: UUID?) throws -> PromiseComment
    /// Owner edit of the owner's own comment.
    func editComment(id: UUID, body: String) throws
    /// Owner delete of any comment, with its replies.
    func deleteComment(id: UUID) throws
    /// The same delete, returning what puts the comment and its replies back (for Undo).
    func deleteCommentRestorably(id: UUID) throws -> MeetRestore?
    /// Called when a watched promise's comments change (owner or agent).
    var onCommentsChange: (() -> Void)? { get set }
    /// Why the observation stopped (GRDB ends it after an error); nil while it runs.
    var observationError: String? { get }
    /// Starts the stopped observation again.
    func retryObservation()
}

extension PromisesStore {
    public var isLoaded: Bool { true }
    public var observationError: String? { nil }
    public func retryObservation() {}
    public func promises(for party: PromisePartyMatch) -> [Promise] {
        allPromises().filter { party.matches(personID: $0.personID, personName: $0.personName) }
    }
}

/// Previews and tests.
@MainActor public final class InMemoryPromisesStore: PromisesStore {
    private var promises: [UUID: Promise]
    private var linkRows: [PromiseLink]
    private var eventRows: [PromiseEvent]
    private var meetings: [PromiseMeeting]
    private var transcripts: [UUID: String]
    private var commentRows: [PromiseComment]
    private var statusRows: [PromiseStatus]
    private let now: () -> Date
    public var onChange: (() -> Void)?
    public var onCommentsChange: (() -> Void)?

    public init(promises: [Promise] = [], links: [PromiseLink] = [], events: [PromiseEvent] = [],
                meetings: [PromiseMeeting] = [], transcripts: [UUID: String] = [:], comments: [PromiseComment] = [],
                statuses: [PromiseStatus] = PromiseStatus.defaults, now: @escaping () -> Date = Date.init) {
        self.promises = Dictionary(uniqueKeysWithValues: promises.map { ($0.id, $0) })
        self.linkRows = links; self.eventRows = events; self.meetings = meetings; self.transcripts = transcripts
        self.commentRows = comments; self.statusRows = statuses; self.now = now
    }
    /// Promises carry the current row of their status (renames and colours show at once).
    private func current(_ promise: Promise) -> Promise {
        var promise = promise
        if let status = statusRows.first(where: { $0.id == promise.status.id }) { promise.status = status }
        return promise
    }
    public func allPromises() -> [Promise] { promises.values.map(current) }
    public func promise(id: UUID) -> Promise? { promises[id].map(current) }
    public func links(promiseID: UUID) -> [PromiseLink] { linkRows.filter { $0.promiseID == promiseID } }
    public func events(promiseID: UUID) -> [PromiseEvent] {
        eventRows.filter { $0.promiseID == promiseID }.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }
    public func meeting(cardID: UUID) -> PromiseMeeting? { meetings.first { $0.id == cardID } }
    public func recentMeetings(limit: Int) -> [PromiseMeeting] { Array(meetings.sorted { $0.date > $1.date }.prefix(limit)) }
    public func anchor(cardID: UUID, at seconds: Int, quote: String) -> PromiseAnchor? {
        transcripts[cardID].flatMap(PromiseTranscriptIndex.init(transcript:))?.locate(at: seconds, quote: quote)
    }

    @discardableResult public func create(_ draft: PromiseDraft) throws -> Promise {
        guard !draft.trimmedTitle.isEmpty else { throw PromisesStoreError.emptyTitle }
        guard !draft.trimmedPerson.isEmpty else { throw PromisesStoreError.missingPerson }
        let stamp = now()
        guard statusRows.ordered.contains(where: { $0.id == draft.status.id }) else { throw PromisesStoreError.rejected(PromiseStatusError.notFound.localizedDescription) }
        let promise = Promise(title: draft.trimmedTitle, description: draft.description, status: draft.status,
                              direction: draft.direction, personID: draft.personID, personName: draft.trimmedPerson,
                              dueDate: draft.dueDate, dueText: draft.dueText, cardID: draft.cardID,
                              closedAt: draft.status.isClosed ? stamp : nil, createdAt: stamp)
        promises[promise.id] = promise
        record(.init(id: nextEventID, promiseID: promise.id, kind: .created, newValue: draft.status.id, cardID: draft.cardID, createdAt: stamp))
        if let url = draft.url, !url.isEmpty { try? insertLink(url: url, title: Person.clean(draft.urlTitle), to: promise.id, at: stamp) }
        onChange?()
        return promise
    }

    public func apply(_ edit: PromiseEdit, to promiseID: UUID) throws {
        guard var promise = promises[promiseID] else { throw PromisesStoreError.promiseNotFound }
        let stamp = now()
        func field(_ name: String, _ old: String?, _ new: String?) {
            guard old != new else { return }
            record(.init(id: nextEventID, promiseID: promiseID, kind: .field, field: name, oldValue: old, newValue: new, createdAt: stamp))
        }
        switch edit {
        case .title(let value):
            let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw PromisesStoreError.emptyTitle }
            field("title", promise.title, title); promise.title = title
        case .description(let value):
            let text = Person.clean(value)
            field("description", promise.description, text); promise.description = text
        case .status(let value):
            guard value.id != promise.status.id else { return }
            guard statusRows.ordered.contains(where: { $0.id == value.id }) else { throw PromisesStoreError.rejected(PromiseStatusError.notFound.localizedDescription) }
            record(.init(id: nextEventID, promiseID: promiseID, kind: .status, field: "status", oldValue: promise.status.id,
                         newValue: value.id, createdAt: stamp))
            promise.status = value
            promise.closedAt = value.isClosed ? stamp : nil
        case .direction(let value):
            field("direction", promise.direction.rawValue, value.rawValue); promise.direction = value
        case .person(let id, let name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw PromisesStoreError.missingPerson }
            field("person", promise.personName, name); promise.personID = id; promise.personName = name
        case .due(let date, let text):
            field("dueDate", promise.dueDate, Person.clean(date))
            promise.dueDate = Person.clean(date); promise.dueText = date == nil ? nil : Person.clean(text)
        case .meeting(let id):
            field("meeting", promise.cardID?.uuidString, id?.uuidString); promise.cardID = id
        }
        promise.updatedAt = stamp
        promises[promiseID] = promise
        onChange?()
    }

    public func addLink(url: String, title: String?, to promiseID: UUID) throws {
        guard promises[promiseID] != nil else { throw PromisesStoreError.promiseNotFound }
        try insertLink(url: url, title: title, to: promiseID, at: now())
        onChange?()
    }
    public func removeLink(id: UUID, from promiseID: UUID) throws {
        guard promises[promiseID] != nil else { throw PromisesStoreError.promiseNotFound }
        guard let link = linkRows.first(where: { $0.id == id && $0.promiseID == promiseID }) else { return }
        linkRows.removeAll { $0.id == id }
        record(.init(id: nextEventID, promiseID: promiseID, kind: .link, oldValue: link.url, note: link.shownTitle, createdAt: now()))
        onChange?()
    }
    public func reopen(_ promiseID: UUID) throws {
        guard let promise = promise(id: promiseID) else { throw PromisesStoreError.promiseNotFound }
        guard promise.status.isClosed else { return }
        let lastClose = events(promiseID: promiseID).last { event in event.kind == .status && statusRows.first { $0.id == event.newValue }?.isClosed == true }
        let previous = lastClose.flatMap { event in statusRows.ordered.first { $0.id == event.oldValue && !$0.isClosed } }
        guard let target = previous ?? statusRows.defaultStatus ?? statusRows.first(in: .unstarted) else { return }
        try apply(.status(target), to: promiseID)
    }

    // MARK: Statuses

    public func allStatuses() -> [PromiseStatus] { statusRows.sorted(by: <) }
    public func statusCounts() -> [String: Int] {
        promises.values.reduce(into: [:]) { counts, promise in counts[promise.status.id, default: 0] += 1 }
    }
    @discardableResult public func addStatus(stage: PromiseStage) throws -> PromiseStatus {
        var name = "New status", index = 2
        while statusRows.ordered.contains(where: { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }) { name = "New status \(index)"; index += 1 }
        let status = PromiseStatus(id: UUID().uuidString, name: name, stage: stage,
                                   position: (statusRows.ordered.filter { $0.stage == stage }.map(\.position).max() ?? -1) + 1)
        statusRows.append(status)
        onChange?()
        return status
    }
    public func updateStatus(_ id: String, name: String?, color: String?, description: String?) throws {
        guard let index = statusRows.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { throw PromiseStatusError.notFound }
        if let name {
            let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw PromiseStatusError.emptyName }
            if statusRows.ordered.contains(where: { $0.id != id && $0.name.compare(value, options: .caseInsensitive) == .orderedSame }) {
                throw PromiseStatusError.nameTaken(value)
            }
            statusRows[index].name = String(value.prefix(PromiseStatusLimit.name))
        }
        if let color { statusRows[index].hex = color.lowercased() }
        if let description { statusRows[index].description = description.trimmingCharacters(in: .whitespacesAndNewlines) }
        onChange?()
    }
    public func setDefaultStatus(_ id: String) throws {
        guard let status = statusRows.ordered.first(where: { $0.id == id }) else { throw PromiseStatusError.notFound }
        guard !status.isClosed else { throw PromiseStatusError.closedDefault }
        for index in statusRows.indices { statusRows[index].isDefault = statusRows[index].id == id }
        onChange?()
    }
    public func moveStatus(_ id: String, to index: Int) throws {
        guard let status = statusRows.ordered.first(where: { $0.id == id }) else { throw PromiseStatusError.notFound }
        var stage = statusRows.ordered.filter { $0.stage == status.stage && $0.id != id }
        stage.insert(status, at: min(max(index, 0), stage.count))
        renumber(stage)
        onChange?()
    }
    public func deleteStatus(_ id: String, movingTo replacement: String) throws {
        guard let status = statusRows.ordered.first(where: { $0.id == id }),
              let target = statusRows.ordered.first(where: { $0.id == replacement }) else { throw PromiseStatusError.notFound }
        guard target.id != id else { throw PromiseStatusError.invalid("Choose another status for its promises.") }
        guard statusRows.ordered.contains(where: { $0.stage == status.stage && $0.id != id }) else { throw PromiseStatusError.lastInStage(status.stage) }
        guard !status.isDefault else { throw PromiseStatusError.deletingDefault }
        for promise in promises.values where promise.status.id == id { try apply(.status(target), to: promise.id) }
        if let index = statusRows.firstIndex(where: { $0.id == id }) { statusRows[index].isDeleted = true }
        renumber(statusRows.ordered.filter { $0.stage == status.stage })
        onChange?()
    }
    private func renumber(_ stage: [PromiseStatus]) {
        for (position, item) in stage.enumerated() {
            if let index = statusRows.firstIndex(where: { $0.id == item.id }) { statusRows[index].position = position }
        }
    }

    // MARK: Comments

    public func comments(promiseID: UUID) -> [PromiseComment] {
        commentRows.filter { $0.promiseID == promiseID }
    }
    public func watchComments(promiseID: UUID) {}
    public func unwatchComments(promiseID: UUID) {}
    @discardableResult public func addComment(_ body: String, to promiseID: UUID, replyTo: UUID?) throws -> PromiseComment {
        try insertComment(body, to: promiseID, replyTo: replyTo, by: .owner)
    }
    public func editComment(id: UUID, body: String) throws {
        guard let index = commentRows.firstIndex(where: { $0.id == id }) else { throw PromisesStoreError.commentNotFound }
        let current = commentRows[index]
        guard current.isOwn(by: .owner) else { throw PromisesStoreError.rejected("Only your own comments can be edited.") }
        guard let text = PromisesStoreError.commentBody(body) else { throw PromisesStoreError.emptyComment }
        guard text != current.body else { return }
        commentRows[index] = PromiseComment(id: id, promiseID: current.promiseID, parentID: current.parentID, author: current.author,
                                            agentName: current.agentName, body: text, createdAt: current.createdAt,
                                            updatedAt: MeetDatabase.timestamp(now()))
        onCommentsChange?()
    }
    public func deleteComment(id: UUID) throws {
        guard commentRows.contains(where: { $0.id == id }) else { throw PromisesStoreError.commentNotFound }
        commentRows.removeAll { $0.id == id || $0.parentID == id }
        onCommentsChange?()
    }
    public func deleteCommentRestorably(id: UUID) throws -> MeetRestore? {
        let removed = commentRows.filter { $0.id == id || $0.parentID == id }
        try deleteComment(id: id)
        return { [weak self] in
            guard let self else { return }
            self.commentRows += removed.filter { row in !self.commentRows.contains { $0.id == row.id } }
            self.onCommentsChange?()
        }
    }
    /// An agent comment as it arrives from MCP (previews and tests).
    @discardableResult public func recordAgentComment(_ body: String, agent: String, to promiseID: UUID, replyTo: UUID? = nil,
                                                      at date: Date? = nil) throws -> PromiseComment {
        try insertComment(body, to: promiseID, replyTo: replyTo, by: .agent(agent), at: date)
    }
    /// An owner comment at a given time (previews and tests).
    @discardableResult public func recordOwnerComment(_ body: String, to promiseID: UUID, replyTo: UUID? = nil, at date: Date) throws -> PromiseComment {
        try insertComment(body, to: promiseID, replyTo: replyTo, by: .owner, at: date)
    }
    private func insertComment(_ body: String, to promiseID: UUID, replyTo: UUID?, by actor: PromiseActor, at date: Date? = nil) throws -> PromiseComment {
        guard promises[promiseID] != nil else { throw PromisesStoreError.promiseNotFound }
        guard let text = PromisesStoreError.commentBody(body) else { throw PromisesStoreError.emptyComment }
        if let replyTo {
            guard let parent = commentRows.first(where: { $0.id == replyTo }) else { throw PromisesStoreError.commentNotFound }
            guard parent.parentID == nil, parent.promiseID == promiseID else { throw PromisesStoreError.rejected("Replies go under the first comment.") }
        }
        let comment = PromiseComment(promiseID: promiseID, parentID: replyTo, author: actor.isAgent ? .agent : .owner, agentName: actor.name,
                                     body: text, createdAt: MeetDatabase.timestamp(date ?? now()))
        commentRows.append(comment)
        onCommentsChange?()
        return comment
    }

    // MARK: Test and preview hooks (the agent path is the MCP write layer)

    /// An agent change as it arrives from MCP: tests and previews use it to show «Dot» in Activity.
    public func recordAgent(_ event: PromiseEvent, status: PromiseStatus? = nil) {
        let event = PromiseEvent(id: nextEventID, promiseID: event.promiseID, kind: event.kind, agent: event.agent, field: event.field,
                                 oldValue: event.oldValue, newValue: event.newValue, cardID: event.cardID, quote: event.quote,
                                 quoteAt: event.quoteAt, quoteSpeaker: event.quoteSpeaker, quoteState: event.quoteState,
                                 url: event.url, note: event.note, createdAt: event.createdAt)
        record(event)
        if let status, var promise = promises[event.promiseID] {
            promise.status = status; promise.closedAt = status.isClosed ? event.date : nil
            promises[event.promiseID] = promise
        }
        onChange?()
    }

    private var nextEventID: Int64 { (eventRows.map(\.id).max() ?? 0) + 1 }
    private func record(_ event: PromiseEvent) { eventRows.append(event) }
    private func insertLink(url: String, title: String?, to promiseID: UUID, at stamp: Date) throws {
        let normalized: NormalizedNoteLink
        do { normalized = try NormalizedNoteLink.normalize(url, title: title ?? "") }
        catch { throw PromisesStoreError.rejected(NoteLinkEditor.message(for: error)) }
        guard !linkRows.contains(where: { $0.promiseID == promiseID && $0.urlKey == normalized.urlKey }) else {
            throw PromisesStoreError.duplicateLink
        }
        linkRows.append(PromiseLink(promiseID: promiseID, url: normalized.url, title: title, createdAt: stamp))
        record(.init(id: nextEventID, promiseID: promiseID, kind: .link, newValue: normalized.url, note: Person.clean(title), createdAt: stamp))
    }
}

// MARK: - Screen projections

public struct PromiseGroup: Identifiable, Equatable {
    public let direction: PromiseDirection
    public let promises: [Promise]
    public var id: String { direction.rawValue }
    public var title: String { direction.title }
}

/// Due date urgency: the calendar glyph colour (Linear).
public enum PromiseDueUrgency: Equatable { case overdue, soon, later }

/// The other side of a promise: a person card or just a name.
public struct PromiseCounterpart: Equatable {
    public let person: Person?
    public let name: String
    public var displayName: String { person?.displayName ?? name }
}

/// One Activity line.
public struct PromiseActivity: Identifiable, Equatable {
    public let id: Int64
    /// «You» or the agent name.
    public let actor: String
    public let isAgent: Bool
    public let text: String
    public let date: String
    /// `mention`: the quote heard again.
    public let quote: PromiseQuote?
    /// When it happened: places comments between events.
    public var at: Date = .distantPast
    /// «Nov 14, 2025 at 13:00»: the tooltip and VoiceOver (the line shows the relative time).
    public var exactDate = ""
    /// VoiceOver: «Dot changed status from Todo to Done · 3d ago», without stray commas.
    public var accessibilityLabel: String { actor + " " + text + " · " + date }
}

/// «Said at the meeting» and proof quotes: utterance style (avatar, name, time, text),
/// or cut/deleted placeholder (screens 12–13).
public struct PromiseQuote: Equatable {
    public let meeting: PromiseMeeting?
    public let speaker: String
    public let person: Person?
    public let time: String?
    public let text: String
    public let state: PromiseQuoteState
    /// Formatted date shown on the second line for cut («Jan 17») or deleted («Jan 17»).
    public let stateDate: String?
    public init(meeting: PromiseMeeting?, speaker: String, person: Person? = nil, time: String?, text: String,
                state: PromiseQuoteState = .visible, stateDate: String? = nil) {
        self.meeting = meeting; self.speaker = speaker; self.person = person; self.time = time; self.text = text
        self.state = state; self.stateDate = stateDate
    }
    /// First line for cut/deleted state: `Fragment cut in “<title>”`.
    public var cutHeadline: String? {
        guard let title = state.sourceMeetingTitle else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Fragment cut" : "Fragment cut in “\(trimmed)”"
    }
    /// Second line for cut/deleted state: `Restore until <date>` or `Deleted <date>`.
    public var cutDetail: String? {
        switch state {
        case .visible: nil
        case .cut: stateDate.map { "Restore until \($0)" }
        case .deleted: stateDate.map { "Deleted \($0)" }
        }
    }
}

/// «Dot closed this promise» card on a promise closed by an agent.
public struct PromiseCloseCard: Equatable {
    public let agent: String
    public let status: PromiseStatus
    public let date: String
    /// Why an agent canceled.
    public let reason: String?
    public let proof: PromiseQuote?
    public let url: String?
}

/// Where «Said at the meeting» or the line under a transcript line leads: the meeting's transcript line.
public struct PromiseJump: Equatable, Identifiable {
    public let cardID: UUID
    /// `TranscriptUtterance.id`; nil opens the meeting's transcript at the top.
    public let utterance: Int?
    public let id = UUID()
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Screen state for Promises: navigation inside the section, grouping and formatting.
@MainActor @Observable public final class PromisesModel {
    /// Every read of the store registers `storeToken`: a store change (or an owner edit)
    /// re-renders exactly the views that read people or promises through it.
    public private(set) var store: any PromisesStore {
        get { _ = storeToken; return storage }
        set { storage = newValue }
    }
    @ObservationIgnored private(set) var storage: any PromisesStore
    private var storeToken = 0
    /// Bumped by comment changes only: the list and properties do not re-render for a comment.
    var commentsToken = 0
    /// The last comment write that failed (shown under the composer).
    public internal(set) var commentError: String?
    /// People for avatars and the person picker (the window's `PeopleModel`).
    @ObservationIgnored public var people: PeopleModel?
    /// Opens a meeting at a transcript line (the window sets it).
    @ObservationIgnored public var openMeeting: ((PromiseJump) -> Void)?
    /// Opens «Restore trimmed» of a recording (MeetModel wires it); nil in previews.
    @ObservationIgnored public var openRestoreTrimmed: ((UUID) -> Void)?
    /// Leaves the meeting page before a promise page opens (the window sets it).
    @ObservationIgnored public var leaveMeeting: (() -> Void)?
    public var isActive = false
    /// Open promise page; nil shows the list.
    public var selectedPromiseID: UUID?
    /// A promise opened over a meeting, so the meeting stays behind.
    public var modalPromiseID: UUID?
    /// Direction: All, I owe, Owed to me.
    public var tab: PromiseTab = .all
    public var statusFilter: PromiseStatusFilter = .open
    /// The New promise window; nil when closed.
    public var draft: PromiseDraft?
    public var createMore = false
    public private(set) var editError: String?
    /// Counts store changes, for views that read through closures.
    public private(set) var revision = 0
    public var timeFormat: MeetTimeFormat = .twentyFourHour
    /// The owner's profile (Settings › Profile); the window sets it.
    @ObservationIgnored public var profile: OwnerProfileModel?
    /// The window's undo (⌘Z and the toast); nil records nothing.
    @ObservationIgnored public var undo: MeetUndo?
    /// Previews and tests without a profile.
    @ObservationIgnored private let fallbackOwnerName: String
    /// The owner's full name from the profile; «You» stays as the label beside it.
    public var ownerName: String {
        guard let profile, !profile.profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallbackOwnerName }
        return profile.displayName
    }
    public var timeZone: TimeZone
    let now: () -> Date
    let followsDatabase: Bool
    /// One transcript index per meeting transcript (long recordings have ~1300 lines).
    @ObservationIgnored private var transcriptIndex: (key: TranscriptKey, index: PromiseTranscriptIndex)?
    private struct TranscriptKey: Equatable { let cardID: UUID; let count: Int; let length: Int }

    public convenience init(store: any PromisesStore, people: PeopleModel? = nil, ownerName: String = "",
                            timeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) {
        self.init(store: store, people: people, ownerName: ownerName, timeZone: timeZone, now: now, followsDatabase: false)
    }
    init(store: any PromisesStore, people: PeopleModel?, ownerName: String, timeZone: TimeZone, now: @escaping () -> Date, followsDatabase: Bool) {
        self.storage = store; self.people = people; self.timeZone = timeZone; self.now = now; self.followsDatabase = followsDatabase
        let owner = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackOwnerName = owner.isEmpty ? "You" : owner
        self.store.onChange = { [weak self] in self?.storeChanged() }
        self.storage.onCommentsChange = { [weak self] in self?.commentsToken &+= 1 }
    }
    /// The window's model: an empty in-memory store until `attachDatabase` gets the database store.
    static func app() -> PromisesModel {
        PromisesModel(store: InMemoryPromisesStore(), people: nil, ownerName: "", timeZone: .current, now: Date.init, followsDatabase: true)
    }
    /// Swaps the store.
    public func attach(_ store: any PromisesStore) {
        self.store.onChange = nil
        self.storage.onCommentsChange = nil
        self.store = store
        self.store.onChange = { [weak self] in self?.storeChanged() }
        self.storage.onCommentsChange = { [weak self] in self?.commentsToken &+= 1 }
        storeChanged()
        commentsToken &+= 1
    }
    /// The app's model: the database store once the database is open; `feed` gives live calendar meetings.
    /// `card`: the window's resolved cards by id; called again on every feed change, which
    /// re-renders meeting chips without refetching the promises.
    func attachDatabase(_ database: MeetDatabase?, feed: @escaping @MainActor () -> [NoteFeedItem],
                        card: (@MainActor (UUID) -> MeetingCard?)? = nil, feedItem: (@MainActor (UUID) -> NoteFeedItem?)? = nil) {
        guard followsDatabase, let database else { return }
        if let attached = storage as? DatabasePromisesStore { attached.cardsChanged(); return }
        attach(DatabasePromisesStore(database: database, feed: feed, card: card, feedItem: feedItem))
    }

    public var selectedPromise: Promise? { selectedPromiseID.flatMap { store.promise(id: $0) } }
    public var modalPromise: Promise? { modalPromiseID.flatMap { store.promise(id: $0) } }
    public func showList() { isActive = true; selectedPromiseID = nil }
    public func open(_ id: UUID) { isActive = true; selectedPromiseID = id; modalPromiseID = nil; editError = nil }
    public func leave() { isActive = false; selectedPromiseID = nil }
    /// From a meeting: the promise opens as a window over it.
    public func present(_ id: UUID) { modalPromiseID = id; editError = nil }
    public func dismissModal() { modalPromiseID = nil }

    /// Unsent comment and reply text per promise, kept in memory while Meet runs.
    struct CommentDraft: Equatable {
        var text = ""
        var replies: [UUID: String] = [:]
        var isEmpty: Bool { text.isEmpty && replies.isEmpty }
    }
    var commentDrafts: [UUID: CommentDraft] = [:]

    /// The notebook interrupts the composer even if only a person or due date was chosen.
    func dismissForRecordingNotes() {
        MeetOpenDialogs.suppressSheetFocusRestore()
        if modalPromiseID != nil { dismissModal() }
        guard let draft else { return }
        if let draftOrigin { interruptedDrafts[draftOrigin] = draft }
        else { keptDraft = draft }
        self.draft = nil
        editError = nil
    }

    /// «Open page» in the window: the full page beside the app sidebar.
    public func openModalAsPage() {
        guard let id = modalPromiseID else { return }
        MeetOpenDialogs.suppressSheetFocusRestore()
        leaveMeeting?()
        open(id)
    }
    /// The promises observation stopped: the list says so and offers Try again.
    public private(set) var loadError: String?
    public func retryLoad() { store.retryObservation(); storeChanged() }
    private func storeChanged() {
        let error = store.observationError
        if loadError != error { loadError = error }
        revision &+= 1
        groupsCache = nil
        if let id = selectedPromiseID, store.promise(id: id) == nil { selectedPromiseID = nil }
        if let id = modalPromiseID, store.promise(id: id) == nil { modalPromiseID = nil }
        if let id = pendingStatusDeletion, !storage.allStatuses().ordered.contains(where: { $0.id == id }) { pendingStatusDeletion = nil }
        storeToken &+= 1
    }

    // MARK: List

    /// Groups for the selected tab (fixed order, no Display menu). Kept until
    /// the store or tab changes or the minute turns over: the list body reads it on every update.
    public var groups: [PromiseGroup] {
        let key = GroupsKey(revision: revision, tab: tab, status: statusFilter, minute: Int64((now().timeIntervalSince1970 / 60).rounded(.down)))
        if let cached = groupsCache, cached.key == key { return cached.groups }
        let groups = computeGroups()
        groupsCache = (key, groups)
        return groups
    }
    private struct GroupsKey: Equatable { let revision: Int; let tab: PromiseTab; let status: PromiseStatusFilter; let minute: Int64 }
    @ObservationIgnored private var groupsCache: (key: GroupsKey, groups: [PromiseGroup])?
    private func computeGroups() -> [PromiseGroup] {
        let closed = statusFilter == .closed
        let visible = store.allPromises().filter { promise in
            guard promise.status.isClosed == closed else { return false }
            switch tab {
            case .owe: return promise.direction == .owe
            case .owed: return promise.direction == .owed
            case .all, .done: return true
            }
        }.sorted(by: Self.order)
        let directions: [PromiseDirection] = tab == .owe ? [.owe] : tab == .owed ? [.owed] : PromiseDirection.allCases
        return directions.compactMap { direction in
            let rows = visible.filter { $0.direction == direction }
            return rows.isEmpty ? nil : PromiseGroup(direction: direction, promises: rows)
        }
    }
    /// No promises at all: the empty state without tabs.
    public var isEmpty: Bool { store.isLoaded && store.allPromises().isEmpty }
    /// The store's first value arrived (in the app it is fetched off the main thread).
    public var isLoaded: Bool { store.isLoaded }
    /// The person page keeps closed promises for a week after closing (Linear «Completed: past week»).
    static let closedWindow: TimeInterval = 7 * 86_400
    private func isRecent(_ promise: Promise, _ current: Date) -> Bool {
        guard promise.status.isClosed else { return true }
        return current.timeIntervalSince(promise.closedAt ?? promise.updatedAt) <= Self.closedWindow
    }
    /// Status order by stage (Triage, Backlog, Unstarted, Started, Completed, Canceled), then the
    /// status position inside its stage (Settings › Promise statuses); then newest.
    static func order(_ lhs: Promise, _ rhs: Promise) -> Bool {
        if lhs.status.id != rhs.status.id { return lhs.status < rhs.status }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    // MARK: Meeting

    /// The meeting's Promises tab: both groups (each with «+») once the meeting has a promise; closed ones too.
    public func meetingGroups(cardID: UUID) -> [PromiseGroup] {
        let rows = meetingPromises(cardID: cardID)
        guard !rows.isEmpty else { return [] }
        return PromiseDirection.allCases.map { direction in PromiseGroup(direction: direction, promises: rows.filter { $0.direction == direction }) }
    }
    public func meetingPromises(cardID: UUID) -> [Promise] {
        store.allPromises().filter { $0.cardID == cardID }.sorted(by: Self.order)
    }
    // MARK: Person page

    /// The person page's Promises tab: «You owe» and «{Name} owes», each with «+» once the
    /// person has a promise; closed ones stay for a week, as on the list.
    public func personGroups(_ person: Person) -> [PromiseGroup] {
        let rows = personPromises(person)
        guard !rows.isEmpty else { return [] }
        return PromiseDirection.allCases.map { direction in PromiseGroup(direction: direction, promises: rows.filter { $0.direction == direction }) }
    }
    /// «Promises N» on the person page: the person's open promises.
    public func personOpenCount(_ person: Person) -> Int { personPromises(person).filter { !$0.status.isClosed }.count }
    /// The second group's title: the person's first name, or the email for a person without a name.
    public static func owesTitle(_ person: Person) -> String {
        (person.name?.split(separator: " ").first.map(String.init) ?? person.displayName) + " owes"
    }
    private func personPromises(_ person: Person) -> [Promise] {
        let party = PromisePartyMatch(personID: person.id, name: person.name ?? "")
        let key = PersonKey(revision: revision, token: storeToken, party: party, minute: Int64((now().timeIntervalSince1970 / 60).rounded(.down)))
        if let cached = personCache, cached.key == key { return cached.promises }
        let current = now()
        let rows = store.promises(for: party).filter { isRecent($0, current) }.sorted(by: Self.order)
        personCache = (key, rows)
        return rows
    }
    private struct PersonKey: Equatable { let revision: Int; let token: Int; let party: PromisePartyMatch; let minute: Int64 }
    @ObservationIgnored private var personCache: (key: PersonKey, promises: [Promise])?

    /// Promises of the meeting keyed by transcript line, for the small line under a line (`marks(for:)`).
    func marks(cardID: UUID, utterances: [TranscriptUtterance]) -> [Int: [Promise]] {
        let promises = meetingPromises(cardID: cardID).filter { $0.quoteAt != nil }
        guard !promises.isEmpty else { return [:] }
        return index(cardID: cardID, utterances: utterances).marks(for: promises)
    }
    private func index(cardID: UUID, utterances: [TranscriptUtterance]) -> PromiseTranscriptIndex {
        let key = TranscriptKey(cardID: cardID, count: utterances.count, length: utterances.reduce(0) { $0 + $1.content.utf8.count })
        if let cached = transcriptIndex, cached.key == key { return cached.index }
        let index = PromiseTranscriptIndex(utterances)
        transcriptIndex = (key, index)
        return index
    }
    /// «Said at the meeting» → the meeting's transcript line (`locate`); without a meeting there is nowhere to go.
    public func jump(for promise: Promise) -> PromiseJump? {
        guard let cardID = promise.cardID else { return nil }
        let line = promise.quoteState.isVisible ? promise.quoteAt.flatMap { store.anchor(cardID: cardID, at: $0, quote: promise.quote ?? "") } : nil
        return PromiseJump(cardID: cardID, utterance: line?.utterance)
    }
    /// «Restore until …» under a cut quote opens its source meeting's trimmed list (screen 12).
    public func restoreAction(_ state: PromiseQuoteState) -> (() -> Void)? {
        guard let recording = state.sourceRecordingID, let open = openRestoreTrimmed else { return nil }
        return { open(recording) }
    }
    public func goToQuote(_ promise: Promise) {
        guard let jump = jump(for: promise) else { return }
        MeetOpenDialogs.suppressSheetFocusRestore()
        modalPromiseID = nil
        leave()
        openMeeting?(jump)
    }

    // MARK: Lookups

    public func counterpart(_ promise: Promise) -> PromiseCounterpart {
        PromiseCounterpart(person: promise.personID.flatMap { people?.store.person(id: $0) }, name: promise.personName)
    }
    public func meeting(_ promise: Promise) -> PromiseMeeting? { promise.cardID.flatMap(store.meeting(cardID:)) }
    public func meeting(cardID: UUID) -> PromiseMeeting? { store.meeting(cardID: cardID) }
    public func links(_ promise: Promise) -> [PromiseLink] { store.links(promiseID: promise.id) }
    public var recentMeetings: [PromiseMeeting] { store.recentMeetings(limit: 50) }
    /// Person picker: every person card, recently met first, filtered by the typed text.
    public func peopleMatching(_ query: String) -> [Person] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Matches the People list order: most recently met first; never met go last, by name.
        let all = people?.rows.map(\.person) ?? []
        guard !text.isEmpty else { return all }
        return all.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.contactEmail?.localizedCaseInsensitiveContains(text) == true }
    }
    /// The owner as the author of comments and activity: the profile name, «You» before one is known.
    public var ownerAuthor: String {
        guard let profile, !profile.profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "You" }
        return profile.displayName
    }
    /// The owner row on a promise (From or To): the name and a «You» tag, one «You» alone
    /// while the profile has no name (`N3`).
    public var ownerSelfLabel: (name: String, tag: String?) { ownerName == "You" ? ("You", nil) : (ownerName, "You") }
    /// The owner's initials for the self avatar.
    public var ownerInitials: String { MeetInitials.of(ownerName) }

    /// When the quote speaker matches this promise's counterpart, reuse the counterpart's
    /// card even if their name in People was changed later.
    private func quotePerson(speaker: String, promise: Promise) -> Person? {
        guard let person = counterpart(promise).person else { return nil }
        let key = PeopleLookup.nameKey(speaker)
        guard !key.isEmpty else { return nil }
        return key == PeopleLookup.nameKey(promise.personName)
            || key == PeopleLookup.nameKey(person.displayName)
            || person.matches(email: speaker) ? person : nil
    }

    private func makeQuote(meeting: PromiseMeeting?, text: String?, speaker: String?, at seconds: Int?,
                           state: PromiseQuoteState, promise: Promise) -> PromiseQuote? {
        let resolved = state.resolvingTitle { store.meeting(cardID: $0)?.title }
        switch resolved {
        case .visible:
            guard let text = Person.clean(text) else { return nil }
            let speakerName = Person.clean(speaker) ?? promise.personName
            return PromiseQuote(meeting: meeting, speaker: speakerName, person: quotePerson(speaker: speakerName, promise: promise),
                                time: seconds.map(Self.timecode), text: text, state: .visible)
        case .cut(_, let restoreUntil, _, _):
            return PromiseQuote(meeting: meeting, speaker: "", person: nil, time: nil, text: "",
                                state: resolved, stateDate: format(restoreUntil, "MMM d"))
        case .deleted(_, let deletedAt):
            return PromiseQuote(meeting: meeting, speaker: "", person: nil, time: nil, text: "",
                                state: resolved, stateDate: short(deletedAt))
        }
    }

    /// «Said at the meeting» quote, when the promise has one (visible, cut or deleted).
    public func quote(_ promise: Promise) -> PromiseQuote? {
        makeQuote(meeting: meeting(promise), text: promise.quote, speaker: promise.quoteSpeaker,
                  at: promise.quoteAt, state: promise.quoteState, promise: promise)
    }
    /// The agent close shown above the quote: the last close, if an agent made it.
    public func closure(_ promise: Promise) -> PromiseCloseCard? {
        guard promise.status.isClosed else { return nil }
        let events = store.events(promiseID: promise.id)
        guard let index = events.lastIndex(where: { $0.kind == .status && $0.newValue == promise.status.id }),
              let agent = events[index].agentName else { return nil }
        let close = events[index]
        let proof = events[(index + 1)...].first { $0.kind == .proof && $0.createdAt == close.createdAt && $0.agent == close.agent }
        let quote = proof.flatMap { event -> PromiseQuote? in
            makeQuote(meeting: event.cardID.flatMap(store.meeting(cardID:)), text: event.quote,
                      speaker: event.quoteSpeaker, at: event.quoteAt, state: event.quoteState, promise: promise)
        }
        return PromiseCloseCard(agent: agent, status: promise.status, date: short(close.date), reason: Person.clean(close.note),
                                proof: quote, url: proof.flatMap { Person.clean($0.url) })
    }
    /// «by Dot» after Done/Canceled in Properties when an agent closed it.
    public func closedBy(_ promise: Promise) -> String? { closure(promise)?.agent }

    public func activity(_ promise: Promise) -> [PromiseActivity] {
        store.events(promiseID: promise.id).compactMap { event in
            let actor = event.agentName ?? ownerAuthor
            let date = relativeTime(event.date), exact = exactTime(event.date)
            let line = { (text: String, quote: PromiseQuote?) in
                PromiseActivity(id: event.id, actor: actor, isAgent: event.agentName != nil, text: text, date: date, quote: quote,
                                at: event.date, exactDate: exact)
            }
            let meetingTitle = event.cardID.flatMap(store.meeting(cardID:))?.title
            switch event.kind {
            case .created:
                return line(meetingTitle.map { "created the promise from " + $0 } ?? "created the promise", nil)
            case .status:
                let old = status(id: event.oldValue)?.name ?? "—"
                let new = status(id: event.newValue)?.name ?? "—"
                if event.note == "reopen" { return line("reopened the promise (\(new))", nil) }
                let reason = Person.clean(event.note).map { ": " + $0 } ?? ""
                return line("changed status from \(old) to \(new)" + reason, nil)
            case .field:
                return line(fieldText(event), nil)
            case .link:
                if let removed = Person.clean(event.oldValue) {
                    let link = PromiseLink(promiseID: promise.id, url: removed, title: event.note)
                    return line("removed " + (link.linearIdentifier ?? link.shownTitle ?? URL(string: removed)?.host ?? "a link"), nil)
                }
                let added = Person.clean(event.newValue) ?? Person.clean(event.url) ?? ""
                let link = PromiseLink(promiseID: promise.id, url: added, title: event.note)
                if let id = link.linearIdentifier { return line("linked \(id) from Linear", nil) }
                return line("added a link " + (link.shownTitle ?? URL(string: added)?.host ?? ""), nil)
            case .mention:
                let quote = makeQuote(meeting: event.cardID.flatMap(store.meeting(cardID:)), text: event.quote,
                                      speaker: event.quoteSpeaker, at: event.quoteAt, state: event.quoteState, promise: promise)
                return line(meetingTitle.map { "heard it again at " + $0 } ?? "heard it again", quote)
            case .proof:
                // The proof belongs to the close card above the quote.
                return nil
            }
        }
    }
    private func fieldText(_ event: PromiseEvent) -> String {
        let new = Person.clean(event.newValue)
        switch event.field {
        case "title": return "renamed the promise"
        case "description": return new == nil ? "removed the description" : "updated the description"
        case "dueDate": return new.flatMap(day).map { "set the due date to " + format($0, "EEE, MMM d") } ?? "removed the due date"
        case "dueText": return new.map { "noted the deadline as «\($0)»" } ?? "removed the deadline wording"
        case "person": return "changed the person to " + (new ?? "")
        case "direction": return new == PromiseDirection.owe.rawValue ? "marked it as I owe" : "marked it as owed to me"
        case "meeting":
            return new.flatMap(UUID.init(uuidString:)).flatMap(store.meeting(cardID:)).map { "moved it to " + $0.title }
                ?? (new == nil ? "removed the meeting" : "moved it to another meeting")
        default: return "changed " + (Person.clean(event.field) ?? "the promise")
        }
    }

    // MARK: Owner edits

    /// `undoable`: false when the caller records its own undo (Inbox Accept and Decline).
    public func setStatus(_ status: PromiseStatus, for id: UUID, undoable: Bool = true) {
        let previous = store.promise(id: id)?.status
        apply(.status(status), id)
        guard undoable, editError == nil, let previous, previous != status else { return }
        undo?.record("Status set to " + status.name, name: "Change Status") { [weak self] in self?.setStatus(previous, for: id) }
    }
    public func setTitle(_ title: String, for id: UUID) { apply(.title(title), id) }
    public func setDescription(_ text: String, for id: UUID) { apply(.description(text), id) }
    public func setDirection(_ direction: PromiseDirection, for id: UUID) { apply(.direction(direction), id) }
    public func setPerson(_ person: Person, for id: UUID) { apply(.person(id: person.id, name: person.displayName), id) }
    public func setPersonName(_ name: String, for id: UUID) { apply(.person(id: nil, name: name), id) }
    public func setDue(_ date: Date?, for id: UUID) { apply(.due(date: date.map(dayString), text: nil), id) }
    public func setMeeting(_ cardID: UUID?, for id: UUID) { apply(.meeting(cardID), id) }
    public func reopen(_ id: UUID) { perform { try store.reopen(id) } }
    public func addLink(url: String, title: String, to id: UUID) throws {
        try store.addLink(url: url, title: Person.clean(title), to: id); editError = nil
    }
    public func removeLink(_ link: PromiseLink) {
        perform { try store.removeLink(id: link.id, from: link.promiseID) }
        guard editError == nil else { return }
        undo?.record("Link removed", name: "Remove Link") { [weak self] in
            guard let self else { return }
            self.perform { try self.store.addLink(url: link.url, title: Person.clean(link.title), to: link.promiseID) }
            guard self.editError == nil, let back = self.store.links(promiseID: link.promiseID).first(where: { $0.urlKey == link.urlKey }) else { return }
            self.undo?.record("Link removed", name: "Remove Link") { [weak self] in self?.removeLink(back) }
        }
    }
    private func apply(_ edit: PromiseEdit, _ id: UUID) { perform { try store.apply(edit, to: id) } }
    private func perform(_ work: () throws -> Void) {
        do { try work(); editError = nil } catch { editError = error.localizedDescription }
        groupsCache = nil
        storeToken &+= 1
    }

    // MARK: Statuses (Settings › Promise statuses)

    /// Live statuses in display order: every picker, group and list follows it.
    public var statuses: [PromiseStatus] { store.allStatuses().ordered }
    /// Any status by id, deleted ones included (history lines).
    public func status(id: String) -> PromiseStatus? { store.allStatuses().first { $0.id == id } }
    /// The status a new promise starts in.
    public var defaultStatus: PromiseStatus { statuses.defaultStatus ?? statuses.first(in: .unstarted) ?? statuses.first ?? .todo }
    public func statuses(in stage: PromiseStage) -> [PromiseStatus] { statuses.filter { $0.stage == stage } }
    /// Inbox Accept: the default status, or the first unstarted one when the default is a triage status.
    public var acceptStatus: PromiseStatus {
        let preferred = defaultStatus
        if preferred.stage != .triage { return preferred }
        return statuses.first(in: .unstarted) ?? statuses.first(in: .backlog) ?? .todo
    }
    /// Inbox Decline: the first canceled status, whatever it is called now.
    public var declineStatus: PromiseStatus { statuses.first(in: .canceled) ?? .canceled }
    public var statusCounts: [String: Int] { store.statusCounts() }
    /// The last Settings › Promise statuses write that failed.
    public internal(set) var statusError: String?
    /// Which status row failed a rename, so the error sits under that row instead of the page bottom.
    public internal(set) var statusRenameErrorID: String?
    /// Delete status confirmation for this status; nil when closed.
    public var pendingStatusDeletion: String?
    @discardableResult public func addStatus(in stage: PromiseStage) -> PromiseStatus? {
        var added: PromiseStatus?
        statusWrite { added = try store.addStatus(stage: stage) }
        return added
    }
    @discardableResult public func renameStatus(_ id: String, to name: String) -> Bool {
        statusWrite { try store.updateStatus(id, name: name, color: nil, description: nil) }
        statusRenameErrorID = statusError == nil ? nil : id
        return statusError == nil
    }
    public func setStatusColor(_ id: String, _ color: String) { statusWrite { try store.updateStatus(id, name: nil, color: color, description: nil) } }
    public func setStatusDescription(_ id: String, _ text: String) { statusWrite { try store.updateStatus(id, name: nil, color: nil, description: text) } }
    public func makeDefaultStatus(_ id: String) { statusWrite { try store.setDefaultStatus(id) } }
    @discardableResult public func moveStatus(_ id: String, to index: Int) -> Bool {
        guard let status = statuses.first(where: { $0.id == id }) else { return false }
        let stageIDs = statuses(in: status.stage).map(\.id)
        guard MeetReorder.moved(stageIDs, id, to: index) != stageIDs else { return false }
        statusWrite { try store.moveStatus(id, to: index) }
        return statusError == nil
    }
    /// One step up (-1) or down (+1) inside the stage.
    public func moveStatus(_ id: String, by offset: Int) {
        guard let status = statuses.first(where: { $0.id == id }), let index = statuses(in: status.stage).firstIndex(of: status) else { return }
        moveStatus(id, to: index + offset)
    }
    public func deleteStatus(_ id: String, movingTo replacement: String) { statusWrite { try store.deleteStatus(id, movingTo: replacement) } }
    public func clearStatusError() { statusError = nil; statusRenameErrorID = nil }
    private func statusWrite(_ work: () throws -> Void) {
        statusRenameErrorID = nil
        do { try work(); statusError = nil } catch { statusError = error.localizedDescription }
        groupsCache = nil
        storeToken &+= 1
    }

    // MARK: New promise

    // Match the place that opened the composer, even after the draft changes meeting or direction.
    private struct DraftOrigin: Hashable {
        let direction: PromiseDirection
        let cardID: UUID?
        let personID: UUID?
    }
    @ObservationIgnored private var draftOrigin: DraftOrigin?
    @ObservationIgnored private var interruptedDrafts: [DraftOrigin: PromiseDraft] = [:]
    @ObservationIgnored private var keptDraft: PromiseDraft?

    /// New promise from the same place reopens the unfinished draft.
    public func startNew(direction: PromiseDirection = .owe, cardID: UUID? = nil, person: Person? = nil) {
        let origin = DraftOrigin(direction: direction, cardID: cardID, personID: person?.id)
        draftOrigin = origin
        if let interrupted = interruptedDrafts.removeValue(forKey: origin) {
            draft = interrupted
            editError = nil
            return
        }
        var next = PromiseDraft(direction: direction, cardID: cardID, status: defaultStatus)
        if let kept = keptDraft, kept.cardID == cardID, kept.direction == direction { next = kept }
        keptDraft = nil
        if let person { next.personID = person.id; next.personName = person.displayName }
        draft = next; editError = nil
    }
    /// Closes the composer; typed text stays for the next New promise from the same place.
    public func cancelNew() {
        if let draft, !draft.trimmedTitle.isEmpty || !draft.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            keptDraft = draft
        }
        draft = nil; editError = nil
    }
    /// Typing or choosing in the composer: an old error goes as soon as something changes.
    public func editDraft(_ change: (inout PromiseDraft) -> Void) {
        guard var next = draft else { return }
        change(&next)
        draft = next
        editError = nil
    }
    public func clearError() { editError = nil }
    /// Why Create promise is disabled, nil when it can be created.
    public var draftMissing: String? { draft?.missing }
    /// Creates the promise; with «Create more» the window stays open with a fresh draft.
    @discardableResult public func createDraft() -> Promise? {
        guard let current = draft else { return nil }
        do {
            let promise = try store.create(current)
            groupsCache = nil
            editError = nil
            draft = createMore ? PromiseDraft(direction: current.direction, cardID: current.cardID, status: defaultStatus) : nil
            return promise
        } catch {
            editError = error.localizedDescription
            return nil
        }
    }

    // MARK: Formatting (en_US, display time zone)

    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }
    func format(_ date: Date, _ pattern: String) -> String { DisplayDateFormatters.string(date, pattern, timeZone: timeZone) }
    /// «Nov 14», or «Nov 14, 2025» in another year.
    func short(_ date: Date) -> String {
        calendar.component(.year, from: date) == calendar.component(.year, from: now()) ? format(date, "MMM d") : format(date, "MMM d, yyyy")
    }
    /// `yyyy-MM-dd` → the day's start in the display zone.
    func day(_ value: String) -> Date? { DisplayDateFormatters.date(value, "yyyy-MM-dd", timeZone: timeZone) }
    func dayString(_ date: Date) -> String { format(date, "yyyy-MM-dd") }
    /// Row chip: «Nov 18».
    public func dueChip(_ promise: Promise) -> String? { promise.dueDate.flatMap(day).map(short) }
    /// Properties: «Fri, Nov 21».
    public func dueLong(_ promise: Promise) -> String? { promise.dueDate.flatMap(day).map { format($0, "EEE, MMM d") } }
    /// Overdue (red), within two days (yellow), later (gray). Closed promises are never urgent.
    public func urgency(_ promise: Promise) -> PromiseDueUrgency {
        guard !promise.status.isClosed, let due = promise.dueDate.flatMap(day) else { return .later }
        let today = calendar.startOfDay(for: now())
        let days = calendar.dateComponents([.day], from: today, to: due).day ?? 0
        return days < 0 ? .overdue : days <= 2 ? .soon : .later
    }
    /// Quote card meeting date: «Fri, Nov 14».
    public func meetingDate(_ meeting: PromiseMeeting) -> String { format(meeting.date, "EEE, MMM d") }
    /// Due presets for the picker.
    public func duePresets() -> [(title: String, date: Date)] {
        let today = calendar.startOfDay(for: now())
        let weekday = calendar.component(.weekday, from: today)
        let friday = calendar.date(byAdding: .day, value: (6 - weekday + 7) % 7, to: today) ?? today
        let untilMonday = (2 - weekday + 7) % 7
        let monday = calendar.date(byAdding: .day, value: untilMonday == 0 ? 7 : untilMonday, to: today) ?? today
        return [("Today", today), ("Tomorrow", calendar.date(byAdding: .day, value: 1, to: today) ?? today),
                ("End of this week", friday), ("Next week", monday)]
    }
    var today: Date { calendar.startOfDay(for: now()) }
    /// Seconds → «12:40» (mm:ss) or «1:02:03».
    nonisolated static func timecode(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

extension PromiseTranscriptIndex {
    /// Screen promises keyed by line id (the same rule as `marks(for:)` over stored rows).
    func marks(for promises: [Promise]) -> [Int: [Promise]] {
        var result: [Int: [Promise]] = [:]
        for promise in promises {
            guard promise.quoteState.isVisible, let at = promise.quoteAt, let anchor = locate(at: at, quote: promise.quote ?? "") else { continue }
            result[anchor.utterance, default: []].append(promise)
        }
        return result
    }
}

extension PromiseDraft {
    /// Why this draft cannot be created yet, nil when it can; a leaving sheet reads its kept draft.
    public var missing: String? {
        if trimmedTitle.count > PromiseLimit.text { return "Shorten the title to \(PromiseLimit.text) characters" }
        if description.trimmingCharacters(in: .whitespacesAndNewlines).count > PromiseLimit.description {
            return "Shorten the description to \(PromiseLimit.description) characters"
        }
        switch (trimmedTitle.isEmpty, trimmedPerson.isEmpty) {
        case (true, true): return "Add a title and choose a person"
        case (true, false): return "Add a title"
        case (false, true): return "Choose who the promise is with"
        case (false, false): return nil
        }
    }
}
