import CryptoKit
import Foundation
import GRDB

// Since Promises data layer. A promise is a row in
// `promises`; `promiseLinks` holds its links and `promiseEvents` its history.
// The owner (app screens) and agents (socket) write through the same functions,
// with `PromiseActor` deciding the agent-only rules: create only in Triage, close
// to a Completed status only with a verified proof, cancel only with a reason.
// Statuses live in `promiseStatuses` (PromiseStatuses.swift).

/// The owner is always one side: `owe` = I owe, `owed` = owed to me.
public enum PromiseDirection: String, CaseIterable, Codable, Sendable {
    case owe, owed
    public var title: String { self == .owe ? "I owe" : "Owed to me" }
}

public enum PromiseEventKind: String, Codable, Sendable { case created, status, field, link, mention, proof }

/// Who writes: the owner in the app, or an agent by name (shown in Activity).
public enum PromiseActor: Equatable, Sendable {
    case owner
    case agent(String)
    /// "" for the owner.
    public var name: String { if case .agent(let name) = self { return name }; return "" }
    public var isAgent: Bool { if case .agent = self { return true }; return false }
    static let nameLimit = 40
    /// Trimmed, one line, at most 40 characters; empty becomes "Agent".
    public static func agentName(_ raw: String?) -> String {
        let name = (raw ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Agent" : String(name.prefix(nameLimit)).trimmingCharacters(in: .whitespaces)
    }
}

public struct PromiseRecord: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let description: String
    public let status: PromiseStatus
    public let direction: PromiseDirection
    /// nil when the second side is a name only, or its person was deleted.
    public let personID: UUID?
    /// Always filled: the person's name at write time, or the typed name.
    public let personName: String
    /// `yyyy-MM-dd` or "".
    public let dueDate: String
    /// The deadline as it was said ("by Friday"), or "".
    public let dueText: String
    /// The meeting card (recording id, else calendar id); nil without a meeting.
    public let cardID: UUID?
    public let quote: String
    /// Seconds into the recording; nil without a quote.
    public let quoteAt: Int?
    public let quoteSpeaker: String
    /// Cut/deleted visibility state of this quote.
    public let quoteState: PromiseQuoteState
    /// Set on entering done/canceled, cleared on leaving them.
    public let closedAt: String?
    public let createdAt: String
    public let updatedAt: String

    public init(id: UUID, title: String, description: String, status: PromiseStatus, direction: PromiseDirection,
                personID: UUID?, personName: String, dueDate: String, dueText: String, cardID: UUID?,
                quote: String, quoteAt: Int?, quoteSpeaker: String, quoteState: PromiseQuoteState = .visible,
                closedAt: String?, createdAt: String, updatedAt: String) {
        self.id = id; self.title = title; self.description = description; self.status = status; self.direction = direction
        self.personID = personID; self.personName = personName; self.dueDate = dueDate; self.dueText = dueText
        self.cardID = cardID; self.quote = quote; self.quoteAt = quoteAt; self.quoteSpeaker = quoteSpeaker
        self.quoteState = quoteState; self.closedAt = closedAt; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct PromiseLink: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let promiseID: UUID
    public let url: String
    public let urlKey: String
    public let title: String
    public let createdAt: String
}

/// One history line. `agent` is "" for the owner.
public struct PromiseEvent: Equatable, Hashable, Sendable, Identifiable {
    public let id: Int64
    /// Stable cross-Mac identifier for append-only sync (U5); empty only for synthetic previews.
    public let eventID: String
    public let promiseID: UUID
    public let kind: PromiseEventKind
    public let agent: String
    /// field events: title, description, direction, person, dueDate, dueText, meeting; status events: status.
    public let field: String
    public let oldValue: String
    public let newValue: String
    public let cardID: UUID?
    public let quote: String
    public let quoteAt: Int?
    public let quoteSpeaker: String
    public let quoteState: PromiseQuoteState
    public let url: String
    /// Cancel reason, `reopen`, or a link title.
    public let note: String
    public let createdAt: String
    public var isOwner: Bool { agent.isEmpty }

    public init(id: Int64, eventID: String = "", promiseID: UUID, kind: PromiseEventKind, agent: String, field: String, oldValue: String,
                newValue: String, cardID: UUID?, quote: String, quoteAt: Int?, quoteSpeaker: String,
                quoteState: PromiseQuoteState = .visible, url: String, note: String, createdAt: String) {
        self.id = id; self.eventID = eventID; self.promiseID = promiseID; self.kind = kind; self.agent = agent; self.field = field
        self.oldValue = oldValue; self.newValue = newValue; self.cardID = cardID; self.quote = quote
        self.quoteAt = quoteAt; self.quoteSpeaker = quoteSpeaker; self.quoteState = quoteState
        self.url = url; self.note = note; self.createdAt = createdAt
    }
}

/// A list row: the promise with its meeting chip and the second side's card.
public struct PromiseListItem: Equatable, Sendable, Identifiable {
    public let promise: PromiseRecord
    public let meetingTitle: String?
    /// The meeting's start (calendar start when linked), ISO UTC.
    public let meetingDate: String?
    public let person: PersonRecord?
    public var id: UUID { promise.id }
}

/// How the current done/canceled status came about (the closure result block).
public struct PromiseClosure: Equatable, Sendable {
    public let status: PromiseStatus
    /// "" when the owner closed it.
    public let agent: String
    public let closedAt: String
    public let reason: String
    public let proofCardID: UUID?
    public let proofQuote: String
    public let proofAt: Int?
    public let proofSpeaker: String
    public let proofQuoteState: PromiseQuoteState
    public let proofURL: String
    public var byAgent: Bool { !agent.isEmpty }

    public init(status: PromiseStatus, agent: String, closedAt: String, reason: String, proofCardID: UUID?,
                proofQuote: String, proofAt: Int?, proofSpeaker: String, proofQuoteState: PromiseQuoteState = .visible,
                proofURL: String) {
        self.status = status; self.agent = agent; self.closedAt = closedAt; self.reason = reason
        self.proofCardID = proofCardID; self.proofQuote = proofQuote; self.proofAt = proofAt
        self.proofSpeaker = proofSpeaker; self.proofQuoteState = proofQuoteState; self.proofURL = proofURL
    }
}

public struct PromiseDetail: Equatable, Sendable {
    public let item: PromiseListItem
    public let links: [PromiseLink]
    /// Oldest first.
    public let events: [PromiseEvent]
    /// nil while the promise is open.
    public let closure: PromiseClosure?
    public var promise: PromiseRecord { item.promise }
}

/// List tabs: All, I owe, Owed to me show open promises; Done shows done and
/// canceled closed since `closedSince` (a week by default, nil for all).
public enum PromiseTab: String, CaseIterable, Sendable {
    case all, owe, owed, done
    public var title: String {
        switch self { case .all: "All"; case .owe: "I owe"; case .owed: "Owed to me"; case .done: "Done" }
    }
}

/// One person's promises (list_promises(person) and the person page): promises with the
/// person's id, plus name-only promises whose name equals the person's name.
public struct PromisePartyMatch: Hashable, Sendable {
    public let personID: UUID?
    /// Normalized (`PromiseTranscriptIndex.normalize`); empty matches no name-only promise.
    public let name: String
    public init(personID: UUID?, name: String) {
        self.personID = personID; self.name = PromiseTranscriptIndex.normalize(name)
    }
    public func matches(personID other: UUID?, personName: String) -> Bool {
        if let other { return other == personID }
        return !name.isEmpty && PromiseTranscriptIndex.normalize(personName) == name
    }
}

public struct PromiseQuery: Equatable, Sendable {
    public var direction: PromiseDirection?
    /// Status ids; nil: every status.
    public var statuses: Set<String>?
    /// Stages; nil: every stage.
    public var stages: Set<PromiseStage>?
    /// Closed promises closed before this moment are left out.
    public var closedSince: Date?
    public var personID: UUID?
    public var cardID: UUID?
    /// Promises on any of these cards (a space page); nil: every card.
    public var cardIDs: Set<UUID>?
    /// Word prefixes (AND) in title, description and the second side's name.
    public var text: String
    public init(direction: PromiseDirection? = nil, statuses: Set<String>? = nil, stages: Set<PromiseStage>? = nil, closedSince: Date? = nil,
                personID: UUID? = nil, cardID: UUID? = nil, cardIDs: Set<UUID>? = nil, text: String = "") {
        self.direction = direction; self.statuses = statuses; self.stages = stages; self.closedSince = closedSince
        self.personID = personID; self.cardID = cardID; self.cardIDs = cardIDs; self.text = text
    }
    public static func tab(_ tab: PromiseTab, closedSince: Date? = Date().addingTimeInterval(-7 * 86_400)) -> PromiseQuery {
        switch tab {
        case .all: PromiseQuery(stages: PromiseStage.open)
        case .owe: PromiseQuery(direction: .owe, stages: PromiseStage.open)
        case .owed: PromiseQuery(direction: .owed, stages: PromiseStage.open)
        case .done: PromiseQuery(stages: PromiseStage.closed, closedSince: closedSince)
        }
    }
    /// Every promise of one meeting card (the meeting's Promises tab).
    public static func meeting(_ cardID: UUID) -> PromiseQuery { PromiseQuery(cardID: cardID) }
}

/// A new promise. The owner may pick any status; an agent creates only in Triage.
public struct PromiseDraft: Equatable, Sendable {
    public var title: String
    public var description: String
    public var status: PromiseStatus
    public var direction: PromiseDirection
    /// A person from `people`; `personName` falls back to the person's name.
    public var personID: UUID?
    public var personName: String
    public var dueDate: String
    public var dueText: String
    public var cardID: UUID?
    public var quote: String
    public var quoteAt: Int?
    /// Optional first link and its title.
    public var url: String?
    public var urlTitle: String
    /// Unsubmitted link popover text kept with the draft; never written to the database.
    public var linkDraftURL: String
    public var linkDraftTitle: String
    public init(title: String, description: String = "", status: PromiseStatus = .new, direction: PromiseDirection,
                personID: UUID? = nil, personName: String = "", dueDate: String = "", dueText: String = "",
                cardID: UUID? = nil, quote: String = "", quoteAt: Int? = nil, url: String? = nil, urlTitle: String = "",
                linkDraftURL: String = "", linkDraftTitle: String = "") {
        self.title = title; self.description = description; self.status = status; self.direction = direction
        self.personID = personID; self.personName = personName; self.dueDate = dueDate; self.dueText = dueText
        self.cardID = cardID; self.quote = quote; self.quoteAt = quoteAt; self.url = url; self.urlTitle = urlTitle
        self.linkDraftURL = linkDraftURL; self.linkDraftTitle = linkDraftTitle
    }
}

/// The second side: a person (name filled from the card when `name` is empty) or a name only.
public struct PromiseParty: Equatable, Sendable {
    public var personID: UUID?
    public var name: String
    public init(personID: UUID? = nil, name: String = "") { self.personID = personID; self.name = name }
}

/// Field changes; nil leaves a field unchanged, "" clears text fields. Each
/// changed field writes one history event.
public struct PromiseChanges: Equatable, Sendable {
    public enum Meeting: Equatable, Sendable { case set(UUID), clear }
    public var title: String?
    public var description: String?
    public var direction: PromiseDirection?
    public var party: PromiseParty?
    public var dueDate: String?
    public var dueText: String?
    public var meeting: Meeting?
    public init(title: String? = nil, description: String? = nil, direction: PromiseDirection? = nil, party: PromiseParty? = nil,
                dueDate: String? = nil, dueText: String? = nil, meeting: Meeting? = nil) {
        self.title = title; self.description = description; self.direction = direction; self.party = party
        self.dueDate = dueDate; self.dueText = dueText; self.meeting = meeting
    }
    public var isEmpty: Bool { self == PromiseChanges() }
}

/// What proves a closure: a quote with its second (on `cardID`, else the
/// promise's meeting) that passes `verifies`, or a link.
public struct PromiseProof: Equatable, Sendable {
    public var cardID: UUID?
    public var quote: String
    public var at: Int?
    public var url: String?
    public init(cardID: UUID? = nil, quote: String = "", at: Int? = nil, url: String? = nil) {
        self.cardID = cardID; self.quote = quote; self.at = at; self.url = url
    }
}

public enum PromiseError: LocalizedError, Equatable {
    case notFound
    case invalid(String)
    case proofRequired(String)
    case proofReused
    case reasonRequired
    /// An exact title shared by several promises.
    case ambiguous([PromiseRecord])
    public var code: String {
        switch self {
        case .ambiguous: "ambiguous"
        case .notFound: "promise_not_found"
        case .invalid: "invalid_request"
        case .proofRequired: "proof_required"
        case .proofReused: "proof_reused"
        case .reasonRequired: "reason_required"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: return "Promise not found. Find it with list_promises and pass its id."
        case .invalid(let message): return message
        case .proofRequired(let detail):
            return "A completed status needs proof: proof with quote and at (words of a transcript line at most 2 s from at), or proof url. " + detail
        case .proofReused:
            return "This proof was used before: the owner reopened the promise after it closed with it. Close it only with new proof."
        case .reasonRequired: return "A canceled status needs reason: one line on why the promise is no longer needed."
        case .ambiguous(let promises):
            return "\(promises.count) promises have this title. Pass one of these ids: " + promises.map { "\($0.id.uuidString), \($0.personName)" }.joined(separator: "; ")
        }
    }
}

enum PromiseLimit {
    static let text = 200
    static let description = 5000
    static let quote = 1000
    static let reason = 500
    /// The longest recording second accepted (24 h).
    static let seconds = 86_400
}

extension AppDatabase {
    /// Deterministic UUIDv8 derived from the immutable v34 columns of a legacy `promiseEvents` row
    /// plus its local `id` (so identical events on the same promise stay distinct and keep their
    /// original recording order when timestamps match). Excludes mutable columns (`cardID`, `quote`,
    /// `quoteAt`, `quoteSpeaker`, `url`, `note`) so two copies of one v34 database assign matching IDs
    /// to shared history even if mutable fields diverged before upgrade, while divergent pre-migration
    /// events that reused the same local `id` receive distinct IDs.
    static func legacyPromiseEventID(
        promiseID: String,
        localID: Int64,
        kind: String,
        agent: String,
        field: String,
        oldValue: String,
        newValue: String,
        createdAt: String
    ) -> String {
        var data = Data()
        func appendField(_ value: String) {
            let utf8 = Array(value.utf8)
            var length = UInt64(utf8.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: utf8)
        }
        appendField("since.promiseEvents.v35.legacyID.v1")
        appendField(promiseID)
        appendField(String(localID))
        appendField(kind)
        appendField(agent)
        appendField(field)
        appendField(oldValue)
        appendField(newValue)
        appendField(createdAt)
        let hash = Array(SHA256.hash(data: data).prefix(10))
        let orderedID = UInt64(max(0, localID)) & 0x0000_FFFF_FFFF_FFFF
        return UUID(uuid: (
            UInt8((orderedID >> 40) & 0xFF),
            UInt8((orderedID >> 32) & 0xFF),
            UInt8((orderedID >> 24) & 0xFF),
            UInt8((orderedID >> 16) & 0xFF),
            UInt8((orderedID >> 8) & 0xFF),
            UInt8(orderedID & 0xFF),
            0x80 | (hash[0] & 0x0f), // RFC 9562 UUIDv8 (SHA-256 derived)
            hash[1],
            0x80 | (hash[2] & 0x3f), // RFC 4122/9562 variant
            hash[3], hash[4], hash[5], hash[6], hash[7], hash[8], hash[9]
        )).uuidString
    }

    /// Generates a monotonic RFC 9562 UUIDv7 for a new `promiseEvents` row so events written with
    /// the same `createdAt` keep their exact recording order both locally and across Macs (AC8).
    static func nextPromiseEventID(promiseID: UUID, createdAt: String, at date: Date, in db: Database) throws -> String {
        let baseMS = UInt64(max(0, Int64((date.timeIntervalSince1970 * 1000.0).rounded(.towardZero))))
        let maxExisting = try String.fetchOne(
            db.cachedStatement(sql: "SELECT max(eventID) FROM promiseEvents WHERE promiseID = ? AND createdAt = ? AND eventID <> ''"),
            arguments: [promiseID.uuidString, createdAt]
        )

        var rng = SystemRandomNumberGenerator()
        var tail: [UInt8] = (0..<8).map { _ in UInt8.random(in: 0...255, using: &rng) }
        tail[0] = (tail[0] & 0x3F) | 0x80

        func makeUUID(ms48: UInt64, version: UInt8, seq12: UInt16) -> String {
            let clampedMS = ms48 & 0x0000_FFFF_FFFF_FFFF
            let clampedSeq = seq12 & 0x0FFF
            return UUID(uuid: (
                UInt8((clampedMS >> 40) & 0xFF),
                UInt8((clampedMS >> 32) & 0xFF),
                UInt8((clampedMS >> 24) & 0xFF),
                UInt8((clampedMS >> 16) & 0xFF),
                UInt8((clampedMS >> 8) & 0xFF),
                UInt8(clampedMS & 0xFF),
                ((version & 0x0F) << 4) | UInt8((clampedSeq >> 8) & 0x0F),
                UInt8(clampedSeq & 0xFF),
                tail[0], tail[1], tail[2], tail[3], tail[4], tail[5], tail[6], tail[7]
            )).uuidString
        }

        guard let maxExisting else {
            return makeUUID(ms48: baseMS, version: 7, seq12: 0)
        }
        if let parsed = UUID(uuidString: maxExisting) {
            let b = parsed.uuid
            let existingMS: UInt64 =
                (UInt64(b.0) << 40) | (UInt64(b.1) << 32) | (UInt64(b.2) << 24) |
                (UInt64(b.3) << 16) | (UInt64(b.4) << 8)  | UInt64(b.5)
            let existingVer = (b.6 >> 4) & 0x0F
            let existingSeq: UInt16 = (UInt16(b.6 & 0x0F) << 8) | UInt16(b.7)

            let candidate: String
            if baseMS > existingMS {
                candidate = makeUUID(ms48: baseMS, version: 7, seq12: 0)
            } else if existingVer < 7 {
                candidate = makeUUID(ms48: existingMS, version: 7, seq12: 0)
            } else if existingVer == 7 && existingSeq < 0x0FFF {
                candidate = makeUUID(ms48: existingMS, version: 7, seq12: existingSeq + 1)
            } else if existingVer == 8 && existingSeq < 0x0FFF {
                candidate = makeUUID(ms48: existingMS, version: 8, seq12: existingSeq + 1)
            } else if existingMS < 0x0000_FFFF_FFFF_FFFF {
                candidate = makeUUID(ms48: existingMS + 1, version: 7, seq12: 0)
            } else {
                candidate = maxExisting + "-1"
            }
            if candidate > maxExisting {
                return candidate
            }
        }
        return maxExisting + "-1"
    }

    static func registerPromiseEventIDsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v35-promise-event-ids") { db in
            // Forward only: assigns legacy promise history events deterministic cross-Mac UUIDs
            // derived from immutable v34 row fields so copied databases converge without duplicating
            // history; newly inserted events continue to receive random UUIDs (U5).
            // Temporarily suspend `lock_promiseEvents_UPDATE` in this transaction so a database
            // upgrading after a crash mid-recording-edit (non-empty `recordingEditLocks`) still opens.
            let hadLockTrigger = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = 'lock_promiseEvents_UPDATE')"
            ) ?? false
            if hadLockTrigger {
                try db.execute(sql: "DROP TRIGGER lock_promiseEvents_UPDATE")
            }
            try db.execute(sql: "ALTER TABLE promiseEvents ADD COLUMN eventID TEXT NOT NULL DEFAULT ''")
            let legacyRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, promiseID, kind, agent, field, oldValue, newValue, createdAt
                    FROM promiseEvents
                    WHERE eventID = ''
                    ORDER BY id
                    """
            )
            for row in legacyRows {
                let rowID: Int64 = row["id"]
                let legacyID = Self.legacyPromiseEventID(
                    promiseID: row["promiseID"],
                    localID: rowID,
                    kind: row["kind"],
                    agent: row["agent"],
                    field: row["field"],
                    oldValue: row["oldValue"],
                    newValue: row["newValue"],
                    createdAt: row["createdAt"]
                )
                try db.execute(
                    sql: "UPDATE promiseEvents SET eventID = ? WHERE id = ?",
                    arguments: [legacyID, rowID]
                )
            }
            try db.execute(sql: "CREATE UNIQUE INDEX promiseEvents_eventID ON promiseEvents(eventID) WHERE eventID <> ''")
            if hadLockTrigger {
                try db.execute(sql: """
                    CREATE TRIGGER lock_promiseEvents_UPDATE BEFORE UPDATE ON promiseEvents
                    WHEN EXISTS (SELECT 1 FROM recordingEditLocks WHERE cardID IN (OLD.cardID,NEW.cardID))
                    BEGIN SELECT RAISE(ABORT, '\(editInProgress)'); END
                    """)
            }
        }
    }

    // MARK: Reads (app and helper)

    public func promise(_ id: UUID) throws -> PromiseDetail? {
        try writer.read { try Self.promiseDetail(id, in: $0) }
    }
    /// Rows by due date (undated last), then newest first.
    public func promises(_ query: PromiseQuery = PromiseQuery()) throws -> [PromiseListItem] {
        try writer.read { try Self.promiseItems(query, in: $0) }
    }

    // MARK: Observation (app)

    /// A list tab, the meeting's Promises tab or any other query.
    @MainActor public func observePromises(_ query: PromiseQuery, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                           onChange: @escaping @MainActor @Sendable ([PromiseListItem]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.promiseItems(query, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// One promise with links, history and closure; nil once deleted.
    @MainActor public func observePromise(_ id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                          onChange: @escaping @MainActor @Sendable (PromiseDetail?) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.promiseDetail(id, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// The meeting's Promises tab and the lines under its transcript.
    @MainActor public func observeMeetingPromises(_ cardID: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                                  onChange: @escaping @MainActor @Sendable ([PromiseListItem]) -> Void) -> AnyDatabaseCancellable {
        observePromises(.meeting(cardID), onError: onError, onChange: onChange)
    }

    // MARK: Writes (app and socket; the helper opens the database read-only)

    /// Creates a promise. An agent creates only in Triage, and repeating the same
    /// call (meeting, direction, person, normalized title) returns the existing
    /// promise with `created: false`.
    @discardableResult
    /// `materializing`: a live calendar event missing from the database is stored
    /// first, the same path `save_document` and `update_meeting` use.
    public func createPromise(_ draft: PromiseDraft, by actor: PromiseActor = .owner, at date: Date = Date(),
                              id: UUID = UUID(), materializing live: CalendarMeeting? = nil) throws -> (promise: PromiseRecord, created: Bool) {
        let color = live == nil ? nil : profileColor()
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            try Self.materialize(live, as: draft.cardID, color: color, in: db)
            return try Self.createPromise(draft, by: actor, at: date, id: id, recordStamps: trackSync, in: db)
        }
    }
    /// Field changes, one event per changed field.
    @discardableResult
    public func updatePromise(_ id: UUID, _ changes: PromiseChanges, by actor: PromiseActor = .owner, at date: Date = Date(),
                              materializing live: CalendarMeeting? = nil) throws -> PromiseRecord {
        let color = live == nil ? nil : profileColor()
        let card: UUID? = { if case .set(let card)? = changes.meeting { return card }; return nil }()
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            try Self.materialize(live, as: card, color: color, in: db)
            return try Self.updatePromise(id, changes, by: actor, at: date, recordStamps: trackSync, in: db)
        }
    }
    /// The line a promise's quote points at on `cardID`, for «Said at the meeting».
    public func promiseAnchor(cardID: UUID, at seconds: Int, quote: String) throws -> PromiseAnchor? {
        try writer.read { db in try? Self.anchor(cardID: cardID, at: seconds, quote: quote, in: db) }
    }
    /// One promise's history, oldest first: the promise page reads it, the list never does.
    func promiseEvents(_ id: UUID) throws -> [PromiseEvent] {
        try writer.read { db in
            try Row.fetchAll(db, sql: Self.promiseEventSelect + " WHERE promiseEvents.promiseID = ? " + Self.promiseEventOrderSQL,
                             arguments: [id.uuidString]).compactMap(Self.promiseEvent)
        }
    }
    /// Status change. Agents: a Completed status needs a verified `proof`, a Canceled one a `reason`.
    @discardableResult
    public func setPromiseStatus(_ id: UUID, _ status: PromiseStatus, proof: PromiseProof? = nil, reason: String = "",
                                 by actor: PromiseActor = .owner, at date: Date = Date()) throws -> PromiseRecord {
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            return try Self.setPromiseStatus(id, status.id, proof: proof, reason: reason, by: actor, at: date, recordStamps: trackSync, in: db)
        }
    }
    /// The owner's «Reopen»: the status before the last closure (agent's or not),
    /// the default status when that is unknown or deleted. An open promise stays as it is.
    @discardableResult
    public func reopenPromise(_ id: UUID, at date: Date = Date()) throws -> PromiseRecord {
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let current = try Self.requirePromise(id, in: db)
            guard current.status.isClosed else { return current }
            let statuses = try Self.promiseStatuses(in: db)
            let closedIDs = statuses.filter(\.isClosed).map(\.id)
            let last = try Row.fetchOne(db, sql: """
                SELECT oldValue FROM promiseEvents WHERE promiseID = ? AND kind = 'status' AND newValue IN (\(databaseQuestionMarks(count: closedIDs.count)))
                ORDER BY createdAt DESC, eventID DESC, id DESC LIMIT 1
                """, arguments: StatementArguments([id.uuidString] + closedIDs))
            let previous = try (last?["oldValue"] as String?).flatMap { old in statuses.ordered.first { $0.id == old && !$0.isClosed } }
                ?? Self.defaultStatus(in: db)
            try Self.writeStatus(current, to: previous, note: "reopen", by: .owner, at: date, recordStamps: trackSync, in: db)
            return try Self.requirePromise(id, in: db)
        }
    }
    /// The same promise said at another meeting: the meeting and quote join
    /// the history, the status never changes. A repeated mention adds nothing.
    @discardableResult
    public func mentionPromise(_ id: UUID, cardID: UUID, quote: String = "", at seconds: Int? = nil,
                               by actor: PromiseActor = .owner, at date: Date = Date()) throws -> PromiseRecord {
        try writer.write { db in try Self.mentionPromise(id, cardID: cardID, quote: quote, at: seconds, by: actor, date: date, in: db) }
    }
    /// Adds a link; the same address returns the existing link (`created: false`).
    @discardableResult
    public func addPromiseLink(_ id: UUID, url: String, title: String = "", by actor: PromiseActor = .owner,
                               at date: Date = Date()) throws -> (link: PromiseLink, created: Bool) {
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            return try Self.addPromiseLink(id, url: url, title: title, by: actor, at: date, recordStamps: trackSync, in: db)
        }
    }
    public func removePromiseLink(_ linkID: UUID, by actor: PromiseActor = .owner, at date: Date = Date()) throws {
        try writer.write { db in try Self.removePromiseLink(linkID, of: nil, by: actor, at: date, in: db) }
    }
    /// Owner only; agents never delete. Links and history go with the trigger.
    public func deletePromise(_ id: UUID) throws {
        try writer.write { db in
            _ = try Self.requirePromise(id, in: db)
            try db.execute(sql: "DELETE FROM promises WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: Transaction bodies (shared with the agent save)

    static func createPromise(_ draft: PromiseDraft, by actor: PromiseActor, at date: Date, id: UUID = UUID(),
                              recordStamps: Bool? = nil, in db: Database) throws -> (promise: PromiseRecord, created: Bool) {
        let status = try requireStatus(draft.status.id, in: db)
        if actor.isAgent, status.stage != .triage {
            throw PromiseError.invalid("An agent creates promises only in a triage status (New by default). Change the status in a second call by id.")
        }
        let title = try PromiseValidate.title(draft.title)
        let description = try PromiseValidate.description(draft.description)
        let party = try resolveParty(PromiseParty(personID: draft.personID, name: draft.personName), in: db)
        let dueDate = try PromiseValidate.dueDate(draft.dueDate), dueText = try PromiseValidate.line(draft.dueText, field: "dueText")
        let quote = try PromiseValidate.quote(draft.quote)
        if let at = draft.quoteAt { try PromiseValidate.seconds(at) }
        if (!quote.isEmpty || draft.quoteAt != nil) && draft.cardID == nil {
            throw PromiseError.invalid("quote and at point into a meeting transcript: pass meeting too.")
        }
        if let card = draft.cardID { try requireCard(card, in: db) }
        // An agent's quote must be a transcript line within 2 s of `at`, as for proof.
        if actor.isAgent, !quote.isEmpty {
            guard let at = draft.quoteAt else {
                throw PromiseError.invalid("Pass at with quote: the second or timecode of the transcript line the quote comes from.")
            }
            guard let index = try transcriptIndex(cardID: draft.cardID, in: db), index.verifies(at: at, quote: quote) else {
                throw PromiseError.invalid("The quote is not in a transcript line within 2 s of \(PromiseTranscriptIndex.timecode(at)). Read get_transcript and pass the exact words of the line and its time, or create the promise without quote.")
            }
        }
        if actor.isAgent, let existing = try sameCall(title: title, direction: draft.direction, party: party, cardID: draft.cardID, in: db) {
            return (existing, false)
        }
        let speaker = try draft.quoteAt.flatMap { try anchor(cardID: draft.cardID, at: $0, quote: quote, in: db)?.speaker } ?? ""
        let stamp = timestamp(date)
        try db.execute(sql: """
            INSERT INTO promises(id, title, description, status, direction, personID, personName, dueDate, dueText,
                                 cardID, quote, quoteAt, quoteSpeaker, closedAt, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id.uuidString, title, description, status.id, draft.direction.rawValue,
                             party.personID?.uuidString, party.name, dueDate, dueText, draft.cardID?.uuidString, quote,
                             draft.quoteAt, speaker, status.isClosed ? stamp : nil, stamp, stamp])
        let shouldStamp = try recordStamps ?? hasSyncItemsTriggers(in: db)
        if shouldStamp {
            var fields = ["title", "status", "direction", "personName", "createdAt"]
            if !description.isEmpty { fields.append("description") }
            if party.personID != nil { fields.append("personID") }
            if !dueDate.isEmpty { fields.append("dueDate") }
            if !dueText.isEmpty { fields.append("dueText") }
            if draft.cardID != nil { fields.append("cardID") }
            if !quote.isEmpty { fields.append("quote") }
            if draft.quoteAt != nil { fields.append("quoteAt") }
            if !speaker.isEmpty { fields.append("quoteSpeaker") }
            if status.isClosed { fields.append("closedAt") }
            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: id.uuidString, fields: fields, at: date, in: db)
        }
        try addEvent(id, .created, by: actor, newValue: status.id, cardID: draft.cardID, quote: quote,
                     quoteAt: draft.quoteAt, quoteSpeaker: speaker, at: date, in: db)
        if let url = draft.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try addPromiseLink(id, url: url, title: draft.urlTitle, by: actor, at: date, recordStamps: shouldStamp, in: db)
        }
        return (try requirePromise(id, in: db), true)
    }
    static func updatePromise(_ id: UUID, _ changes: PromiseChanges, by actor: PromiseActor, at date: Date,
                              recordStamps: Bool? = nil, in db: Database) throws -> PromiseRecord {
        let current = try requirePromise(id, in: db)
        var updates: [(column: String, value: DatabaseValue)] = []
        var stampedFields: [String] = []
        func record(_ field: String, _ old: String, _ new: String) throws {
            guard old != new else { return }
            try addEvent(id, .field, by: actor, field: field, oldValue: old, newValue: new, at: date, in: db)
        }
        if let raw = changes.title {
            let value = try PromiseValidate.title(raw)
            if value != current.title { updates.append(("title", value.databaseValue)); stampedFields.append("title"); try record("title", current.title, value) }
        }
        if let raw = changes.description {
            let value = try PromiseValidate.description(raw)
            if value != current.description { updates.append(("description", value.databaseValue)); stampedFields.append("description"); try record("description", current.description, value) }
        }
        if let value = changes.direction, value != current.direction {
            updates.append(("direction", value.rawValue.databaseValue)); stampedFields.append("direction"); try record("direction", current.direction.rawValue, value.rawValue)
        }
        if let raw = changes.party {
            let party = try resolveParty(raw, in: db)
            if party.personID != current.personID || party.name != current.personName {
                updates.append(("personID", party.personID?.uuidString.databaseValue ?? .null))
                updates.append(("personName", party.name.databaseValue))
                stampedFields.append(contentsOf: ["personID", "personName"])
                try addEvent(id, .field, by: actor, field: "person", oldValue: current.personName, newValue: party.name, at: date, in: db)
            }
        }
        if let raw = changes.dueDate {
            let value = try PromiseValidate.dueDate(raw)
            if value != current.dueDate { updates.append(("dueDate", value.databaseValue)); stampedFields.append("dueDate"); try record("dueDate", current.dueDate, value) }
        }
        if let raw = changes.dueText {
            let value = try PromiseValidate.line(raw, field: "dueText")
            if value != current.dueText { updates.append(("dueText", value.databaseValue)); stampedFields.append("dueText"); try record("dueText", current.dueText, value) }
        }
        if let meeting = changes.meeting {
            let card: UUID? = { if case .set(let id) = meeting { return id }; return nil }()
            if let card { try requireCard(card, in: db) }
            if card != current.cardID {
                updates.append(("cardID", card?.uuidString.databaseValue ?? .null))
                stampedFields.append("cardID")
                try record("meeting", current.cardID?.uuidString ?? "", card?.uuidString ?? "")
            }
        }
        guard !updates.isEmpty else { return current }
        updates.append(("updatedAt", timestamp(date).databaseValue))
        try db.execute(sql: "UPDATE promises SET " + updates.map { "\($0.column) = ?" }.joined(separator: ", ") + " WHERE id = ?",
                       arguments: StatementArguments(updates.map(\.value) + [id.uuidString.databaseValue]))
        if try recordStamps ?? hasSyncItemsTriggers(in: db) {
            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: id.uuidString, fields: stampedFields, at: date, in: db)
        }
        return try requirePromise(id, in: db)
    }
    static func setPromiseStatus(_ id: UUID, _ statusID: String, proof: PromiseProof?, reason: String,
                                 by actor: PromiseActor, at date: Date, recordStamps: Bool? = nil, in db: Database) throws -> PromiseRecord {
        let current = try requirePromise(id, in: db)
        let status = try requireStatus(statusID, in: db)
        let reason = try PromiseValidate.line(reason, field: "reason", limit: PromiseLimit.reason)
        if proof != nil, status.stage != .completed { throw PromiseError.invalid("Pass proof only with a status of the completed stage, like Done.") }
        guard status.id != current.status.id else { return current }
        var checked: (cardID: UUID?, quote: String, at: Int?, speaker: String, url: String?, urlKey: String?)?
        if let proof {
            let quote = try PromiseValidate.quote(proof.quote)
            if let at = proof.at { try PromiseValidate.seconds(at) }
            let url = proof.url?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            let key = try url.map { try NormalizedNoteLink.normalize($0).urlKey }
            let card = proof.cardID ?? current.cardID
            if let card { try requireCard(card, in: db) }
            if let at = proof.at, !quote.isEmpty {
                guard let index = try transcriptIndex(cardID: card, in: db), index.verifies(at: at, quote: quote) else {
                    throw PromiseError.proofRequired("The quote is not in a transcript line within 2 s of \(PromiseTranscriptIndex.timecode(at)). Read get_transcript again and pass the exact words of the line and its time.")
                }
                checked = (card, quote, at, index.locate(at: at, quote: quote)?.speaker ?? "", url, key)
            } else if url != nil {
                guard quote.isEmpty, proof.at == nil else { throw PromiseError.invalid("Pass proof as quote with at, or as url.") }
                checked = (nil, "", nil, "", url, key)
            } else if !quote.isEmpty || proof.at != nil {
                throw PromiseError.proofRequired("Pass both quote and at.")
            }
        }
        if actor.isAgent {
            if status.stage == .completed {
                guard let checked else { throw PromiseError.proofRequired("") }
                // An owner reopen after a closure by this proof means it was wrong: only a new proof closes again.
                for row in try Row.fetchAll(db, sql: "SELECT cardID, quote, quoteAt, url FROM promiseEvents WHERE promiseID = ? AND kind = 'proof'",
                                            arguments: [id.uuidString]) {
                    let sameQuote = checked.at != nil && (row["quoteAt"] as Int?) == checked.at && (row["cardID"] as String?) == checked.cardID?.uuidString
                        && PromiseTranscriptIndex.normalize(row["quote"]) == PromiseTranscriptIndex.normalize(checked.quote)
                    let sameURL = checked.urlKey != nil && (try? NormalizedNoteLink.normalize(row["url"] as String).urlKey) == checked.urlKey
                    if sameQuote || sameURL { throw PromiseError.proofReused }
                }
            }
            if status.stage == .canceled, reason.isEmpty { throw PromiseError.reasonRequired }
        }
        let shouldStamp = try recordStamps ?? hasSyncItemsTriggers(in: db)
        try writeStatus(current, to: status, note: reason, by: actor, at: date, recordStamps: shouldStamp, in: db)
        if let checked {
            try addEvent(id, .proof, by: actor, cardID: checked.cardID, quote: checked.quote, quoteAt: checked.at,
                         quoteSpeaker: checked.speaker, url: checked.url ?? "", at: date, in: db)
            if let url = checked.url { _ = try addPromiseLink(id, url: url, title: "", by: actor, at: date, recordStamps: shouldStamp, in: db) }
        }
        return try requirePromise(id, in: db)
    }
    static func mentionPromise(_ id: UUID, cardID: UUID, quote rawQuote: String, at seconds: Int?, by actor: PromiseActor,
                               date: Date, in db: Database) throws -> PromiseRecord {
        let current = try requirePromise(id, in: db)
        let quote = try PromiseValidate.quote(rawQuote)
        if let seconds { try PromiseValidate.seconds(seconds) }
        try requireCard(cardID, in: db)
        let normalized = PromiseTranscriptIndex.normalize(quote)
        for row in try Row.fetchAll(db, sql: """
            SELECT CASE WHEN cq.state = 'cut' THEN cq.quote ELSE e.quote END AS quote,
                   CASE WHEN cq.state = 'cut' THEN cq.quoteAt ELSE e.quoteAt END AS quoteAt
            FROM promiseEvents e
            LEFT JOIN recordingCutQuotes cq
              ON (e.kind = 'created' AND cq.ownerKind = 'promise' AND cq.ownerID = e.promiseID)
              OR (e.kind = 'mention' AND cq.ownerKind = 'event' AND cq.ownerID = CAST(e.id AS TEXT))
            WHERE e.promiseID = ? AND e.kind IN ('created', 'mention') AND e.cardID = ?
              AND (cq.state IS NULL OR cq.state = 'cut')
            """, arguments: [id.uuidString, cardID.uuidString])
        where (row["quoteAt"] as Int?) == seconds && PromiseTranscriptIndex.normalize(row["quote"]) == normalized {
            return current
        }
        let speaker = try seconds.flatMap { try anchor(cardID: cardID, at: $0, quote: quote, in: db)?.speaker } ?? ""
        try addEvent(id, .mention, by: actor, cardID: cardID, quote: quote, quoteAt: seconds, quoteSpeaker: speaker, at: date, in: db)
        try touch(id, at: date, in: db)
        return try requirePromise(id, in: db)
    }
    static func addPromiseLink(_ id: UUID, url: String, title rawTitle: String, by actor: PromiseActor, at date: Date,
                               recordStamps: Bool? = nil, in db: Database) throws -> (link: PromiseLink, created: Bool) {
        _ = try requirePromise(id, in: db)
        let title = try PromiseValidate.line(rawTitle, field: "urlTitle")
        let normalized = try NormalizedNoteLink.normalize(url, title: title)
        if let row = try Row.fetchOne(db, sql: "SELECT * FROM promiseLinks WHERE promiseID = ? AND urlKey = ?", arguments: [id.uuidString, normalized.urlKey]) {
            return (promiseLink(row), false)
        }
        let link = PromiseLink(id: UUID(), promiseID: id, url: normalized.url, urlKey: normalized.urlKey, title: title, createdAt: timestamp(date))
        try db.execute(sql: "INSERT INTO promiseLinks(id, promiseID, url, urlKey, title, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
                       arguments: [link.id.uuidString, id.uuidString, link.url, link.urlKey, link.title, link.createdAt])
        if try recordStamps ?? hasSyncItemsTriggers(in: db) {
            var stamped = ["url", "urlKey", "createdAt"].map { ItemSyncStore.childStampKey("links", rowID: link.id.uuidString, field: $0) }
            if !title.isEmpty {
                stamped.append(ItemSyncStore.childStampKey("links", rowID: link.id.uuidString, field: "title"))
            }
            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: id.uuidString, fields: stamped, at: date, in: db)
        }
        try addEvent(id, .link, by: actor, newValue: link.url, note: title, at: date, in: db)
        try touch(id, at: date, in: db)
        return (link, true)
    }

    /// Removes a link (a `link` event with the old url); `promise` set: only that promise's link.
    static func removePromiseLink(_ linkID: UUID, of promise: UUID?, by actor: PromiseActor, at date: Date, in db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM promiseLinks WHERE id = ?", arguments: [linkID.uuidString]) else {
            throw NoteLinkError.notFound
        }
        let link = promiseLink(row)
        guard promise == nil || link.promiseID == promise else { throw NoteLinkError.notFound }
        try db.execute(sql: "DELETE FROM promiseLinks WHERE id = ?", arguments: [linkID.uuidString])
        if try hasSyncItemsTriggers(in: db) {
            try pruneSyncItemFieldStamps(
                kind: ItemSyncKind.promise,
                id: link.promiseID.uuidString,
                prefixes: [ItemSyncStore.childStampPrefix("links", rowID: linkID.uuidString)],
                in: db
            )
        }
        try addEvent(link.promiseID, .link, by: actor, oldValue: link.url, note: link.title, at: date, in: db)
        try touch(link.promiseID, at: date, in: db)
    }

    // MARK: Helpers

    /// Stores a live calendar event as its card when it is the card being written and is not stored yet.
    static func materialize(_ live: CalendarMeeting?, as cardID: UUID?, color: NoteTileColor?, in db: Database) throws {
        guard let live, let color, live.id == cardID else { return }
        let exists = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ? UNION ALL SELECT 1 FROM meetings WHERE id = ?)",
                                       arguments: [live.id.uuidString, live.id.uuidString]) ?? false
        if !exists { try store(live, in: db, profileColor: color) }
    }

    static func writeStatus(_ current: PromiseRecord, to status: PromiseStatus, note: String, by actor: PromiseActor, at date: Date,
                            recordStamps: Bool? = nil, in db: Database) throws {
        let stamp = timestamp(date)
        let closedAt: String? = status.isClosed ? stamp : nil
        try db.execute(sql: "UPDATE promises SET status = ?, closedAt = ?, updatedAt = ? WHERE id = ?",
                       arguments: [status.id, closedAt, stamp, current.id.uuidString])
        if try recordStamps ?? hasSyncItemsTriggers(in: db) {
            try recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: current.id.uuidString, fields: ["status", "closedAt"], at: date, in: db)
        }
        try addEvent(current.id, .status, by: actor, field: "status", oldValue: current.status.id, newValue: status.id,
                     note: note, at: date, in: db)
    }
    static func addEvent(_ id: UUID, _ kind: PromiseEventKind, by actor: PromiseActor, field: String = "", oldValue: String = "",
                         newValue: String = "", cardID: UUID? = nil, quote: String = "", quoteAt: Int? = nil, quoteSpeaker: String = "",
                         url: String = "", note: String = "", at date: Date, eventID: String? = nil, in db: Database) throws {
        let stamp = timestamp(date)
        let resolvedEventID = try eventID ?? nextPromiseEventID(promiseID: id, createdAt: stamp, at: date, in: db)
        try db.execute(sql: """
            INSERT INTO promiseEvents(promiseID, eventID, kind, agent, field, oldValue, newValue, cardID, quote, quoteAt, quoteSpeaker, url, note, createdAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [id.uuidString, resolvedEventID, kind.rawValue, actor.name, field, oldValue, newValue, cardID?.uuidString, quote, quoteAt,
                             quoteSpeaker, url, note, stamp])
    }
    private static func touch(_ id: UUID, at date: Date, in db: Database) throws {
        try db.execute(sql: "UPDATE promises SET updatedAt = ? WHERE id = ?", arguments: [timestamp(date), id.uuidString])
    }
    static func requirePromise(_ id: UUID, in db: Database) throws -> PromiseRecord {
        guard let row = try Row.fetchOne(db, sql: promiseSelect + " WHERE promises.id = ?", arguments: [id.uuidString]), let promise = promise(row) else {
            throw PromiseError.notFound
        }
        return promise
    }
    private static func requireCard(_ id: UUID, in db: Database) throws {
        _ = try MeetingCardResolver.resolve(id, in: db)
    }
    /// A person's name fills an empty name; a name alone keeps personID nil.
    static func resolveParty(_ party: PromiseParty, in db: Database) throws -> (personID: UUID?, name: String) {
        let name = try PromiseValidate.line(party.name, field: "personName")
        if let id = party.personID {
            guard let person = try person(id, in: db) else { throw PersonError.notFound }
            return (id, name.isEmpty ? person.displayName : name)
        }
        guard !name.isEmpty else { throw PromiseError.invalid("Pass the other side: person (an id, email or name from list_people) or personName.") }
        return (nil, name)
    }
    private static func partyKey(_ personID: UUID?, _ name: String) -> String {
        personID.map { "id:" + $0.uuidString } ?? "name:" + PromiseTranscriptIndex.normalize(name)
    }
    private static func sameCall(title: String, direction: PromiseDirection, party: (personID: UUID?, name: String), cardID: UUID?,
                                 in db: Database) throws -> PromiseRecord? {
        let key = partyKey(party.personID, party.name), normalized = PromiseTranscriptIndex.normalize(title)
        return try Row.fetchAll(db, sql: promiseSelect + " WHERE direction = ? AND cardID IS ? ORDER BY createdAt, promises.id",
                                arguments: [direction.rawValue, cardID?.uuidString]).compactMap(promise).first {
            partyKey($0.personID, $0.personName) == key && PromiseTranscriptIndex.normalize($0.title) == normalized
        }
    }
    /// The card's stored transcript, parsed once; nil without a recording or Since's own format.
    static func transcriptIndex(cardID: UUID?, in db: Database) throws -> PromiseTranscriptIndex? {
        guard let cardID, let recording = try MeetingCardResolver.resolve(cardID, in: db).recording else { return nil }
        let text = try String.fetchOne(db, sql: "SELECT transcript FROM notes WHERE id = ?", arguments: [recording.id.uuidString]) ?? ""
        return PromiseTranscriptIndex(transcript: text)
    }
    static func anchor(cardID: UUID?, at seconds: Int, quote: String, in db: Database) throws -> PromiseAnchor? {
        try transcriptIndex(cardID: cardID, in: db)?.locate(at: seconds, quote: quote)
    }

    /// `cards`: a card index the caller already built from this transaction's snapshot.
    static func promiseItems(_ query: PromiseQuery, in db: Database, cards: [UUID: MeetingCard]? = nil) throws -> [PromiseListItem] {
        var filters: [String] = [], arguments: [DatabaseValueConvertible?] = []
        if let direction = query.direction { filters.append("direction = ?"); arguments.append(direction.rawValue) }
        if let statuses = query.statuses {
            guard !statuses.isEmpty else { return [] }
            filters.append("status IN (" + databaseQuestionMarks(count: statuses.count) + ")")
            arguments += statuses.sorted()
        }
        if let stages = query.stages {
            guard !stages.isEmpty else { return [] }
            filters.append("COALESCE(s.stage, CASE WHEN promises.closedAt IS NOT NULL THEN 'completed' ELSE 'unstarted' END) IN (" + databaseQuestionMarks(count: stages.count) + ")")
            arguments += stages.map(\.rawValue).sorted()
        }
        if let since = query.closedSince {
            filters.append("(closedAt IS NULL OR closedAt >= ?)"); arguments.append(timestamp(since))
        }
        if let person = query.personID { filters.append("personID = ?"); arguments.append(person.uuidString) }
        if let card = query.cardID { filters.append("cardID = ?"); arguments.append(card.uuidString) }
        if let cards = query.cardIDs {
            guard !cards.isEmpty else { return [] }
            filters.append("cardID IN (" + databaseQuestionMarks(count: cards.count) + ")")
            arguments += cards.map(\.uuidString).sorted()
        }
        let sql = promiseSelect + (filters.isEmpty ? "" : " WHERE " + filters.joined(separator: " AND "))
        let records = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments)).compactMap(promise)
            .filter { MCPServer.titleMatches([$0.title, $0.description, $0.personName].joined(separator: " "), query: query.text) }
            .sorted(by: listOrder)
        return try items(records, in: db, cards: cards)
    }
    /// Due date ascending (undated last), then newest first, then id.
    static func listOrder(_ a: PromiseRecord, _ b: PromiseRecord) -> Bool {
        listKey(a) < listKey(b)
    }
    static func listKey(_ promise: PromiseRecord) -> PromiseListKey {
        PromiseListKey(dueDate: promise.dueDate, createdAt: promise.createdAt, id: promise.id.uuidString)
    }
    /// Cards one promise answer names (its meeting, mentions, proofs, and cut-quote sources), resolved
    /// one by one instead of indexing every card.
    static func promiseCards(_ id: UUID, in db: Database) throws -> [UUID: MeetingCard] {
        var ids = Set(try String.fetchAll(db, sql: """
            SELECT cardID FROM promises WHERE id = ? AND cardID IS NOT NULL
            UNION SELECT cardID FROM promiseEvents WHERE promiseID = ? AND cardID IS NOT NULL
            """, arguments: [id.uuidString, id.uuidString]).compactMap(UUID.init(uuidString:)))
        for raw in try String.fetchAll(db, sql: "SELECT recordingID FROM recordingCutQuotes WHERE promiseID = ? AND state = 'cut'",
                                       arguments: [id.uuidString]) {
            if let recording = UUID(uuidString: raw) { ids.insert(RecordingNote.id(recording)) }
        }
        return try MeetingCardResolver.cards(Array(ids), in: db)
    }
    /// Card id -> card from one snapshot of the transaction.
    static func cardIndex(in db: Database) throws -> [UUID: MeetingCard] {
        Dictionary(MeetingCardResolver(snapshot: try fetchMeetingSnapshot(db)).cards.map { ($0.id, $0) }) { first, _ in first }
    }
    private static func items(_ records: [PromiseRecord], in db: Database, cards known: [UUID: MeetingCard]?) throws -> [PromiseListItem] {
        let cards: [UUID: MeetingCard] = try known ?? (records.contains { $0.cardID != nil } ? cardIndex(in: db) : [:])
        var people: [UUID: PersonRecord] = [:]
        for id in Set(records.compactMap(\.personID)) { people[id] = try person(id, in: db) }
        return records.map { promise in
            let card = promise.cardID.flatMap { cards[$0] }
            return PromiseListItem(promise: promise, meetingTitle: card?.title, meetingDate: card.map { $0.meeting?.start ?? $0.start },
                                   person: promise.personID.flatMap { people[$0] })
        }
    }
    static func promiseDetail(_ id: UUID, in db: Database, cards: [UUID: MeetingCard]? = nil) throws -> PromiseDetail? {
        guard let row = try Row.fetchOne(db, sql: promiseSelect + " WHERE promises.id = ?", arguments: [id.uuidString]), let record = promise(row) else { return nil }
        let links = try Row.fetchAll(db, sql: "SELECT * FROM promiseLinks WHERE promiseID = ? ORDER BY createdAt, rowid", arguments: [id.uuidString]).map(promiseLink)
        let events = try Row.fetchAll(db, sql: promiseEventSelect + " WHERE promiseEvents.promiseID = ? " + promiseEventOrderSQL, arguments: [id.uuidString]).compactMap(promiseEvent)
        return PromiseDetail(item: try items([record], in: db, cards: cards)[0], links: links, events: events, closure: closure(record, events))
    }
    /// Canonical cross-Mac ordering of promise history (AC2, AC8): `created` always first, then
    /// chronological by `createdAt`, then monotonic `eventID` (preserving exact recording order
    /// for same-timestamp events both locally and across Macs), and local `id`.
    static let promiseEventOrderSQL = """
        ORDER BY CASE WHEN promiseEvents.kind = 'created' THEN 0 ELSE 1 END,
                 promiseEvents.createdAt,
                 promiseEvents.eventID,
                 promiseEvents.id
        """
    private static func closure(_ promise: PromiseRecord, _ events: [PromiseEvent]) -> PromiseClosure? {
        guard promise.status.isClosed, let index = events.lastIndex(where: { $0.kind == .status && $0.newValue == promise.status.id }) else { return nil }
        let status = events[index]
        let proof = events[(index + 1)...].first { $0.kind == .proof && $0.createdAt == status.createdAt && $0.agent == status.agent }
        return PromiseClosure(status: promise.status, agent: status.agent, closedAt: promise.closedAt ?? status.createdAt, reason: status.note,
                              proofCardID: proof?.cardID, proofQuote: proof?.quote ?? "", proofAt: proof?.quoteAt,
                              proofSpeaker: proof?.quoteSpeaker ?? "", proofQuoteState: proof?.quoteState ?? .visible,
                              proofURL: proof?.url ?? "")
    }
    /// Promise rows with their status and cut quote state (every read of `promises` goes through it).
    /// LEFT JOIN keeps promises readable if a custom status arrives after the promise during sync.
    static let promiseSelect = """
        SELECT promises.*, s.name AS statusName, s.stage AS statusStage, s.color AS statusColor, s.description AS statusDescription,
               s.position AS statusPosition, s.isDefault AS statusDefault, s.deletedAt AS statusDeletedAt,
               cq.state AS cutQuoteState, cq.sourceTitle AS cutQuoteSourceTitle, cq.restoreUntil AS cutQuoteRestoreUntil,
               cq.deletedAt AS cutQuoteDeletedAt, cq.recordingID AS cutQuoteRecordingID, cq.piece AS cutQuotePiece
        FROM promises
        LEFT JOIN promiseStatuses s ON s.id = promises.status
        LEFT JOIN recordingCutQuotes cq ON cq.ownerKind = 'promise' AND cq.ownerID = promises.id
        """
    /// History rows joined with cut quote state (`created` inherits the promise's state; `proof`/`mention` use their own).
    static let promiseEventSelect = """
        SELECT promiseEvents.*,
               cq.state AS cutQuoteState, cq.sourceTitle AS cutQuoteSourceTitle, cq.restoreUntil AS cutQuoteRestoreUntil,
               cq.deletedAt AS cutQuoteDeletedAt, cq.recordingID AS cutQuoteRecordingID, cq.piece AS cutQuotePiece
        FROM promiseEvents
        LEFT JOIN recordingCutQuotes cq ON (
            (promiseEvents.kind = 'created' AND cq.ownerKind = 'promise' AND cq.ownerID = promiseEvents.promiseID)
            OR (promiseEvents.kind IN ('proof', 'mention') AND cq.ownerKind = 'event' AND cq.ownerID = CAST(promiseEvents.id AS TEXT))
        )
        """
    static func promiseRecord(_ row: Row) -> PromiseRecord? { promise(row) }
    private static func promise(_ row: Row) -> PromiseRecord? {
        guard let id = UUID(uuidString: row["id"]),
              let direction = PromiseDirection(rawValue: row["direction"]) else { return nil }
        let statusID: String = row["status"]
        let closedAt: String? = row["closedAt"]
        let status: PromiseStatus
        if let stageRaw: String = row["statusStage"], let stage = PromiseStage(rawValue: stageRaw) {
            status = PromiseStatus(id: statusID, name: row["statusName"], stage: stage, hex: row["statusColor"],
                                   description: row["statusDescription"], position: row["statusPosition"], isDefault: row["statusDefault"],
                                   isDeleted: (row["statusDeletedAt"] as String?) != nil)
        } else {
            status = PromiseStatus(id: statusID, name: statusID, stage: closedAt != nil ? .completed : .unstarted)
        }
        return PromiseRecord(id: id, title: row["title"], description: row["description"], status: status, direction: direction,
                             personID: (row["personID"] as String?).flatMap(UUID.init(uuidString:)), personName: row["personName"],
                             dueDate: row["dueDate"], dueText: row["dueText"], cardID: (row["cardID"] as String?).flatMap(UUID.init(uuidString:)),
                             quote: row["quote"], quoteAt: row["quoteAt"], quoteSpeaker: row["quoteSpeaker"],
                             quoteState: quoteState(row), closedAt: closedAt,
                             createdAt: row["createdAt"], updatedAt: row["updatedAt"])
    }
    private static func promiseLink(_ row: Row) -> PromiseLink {
        PromiseLink(id: UUID(uuidString: row["id"])!, promiseID: UUID(uuidString: row["promiseID"])!, url: row["url"], urlKey: row["urlKey"],
                    title: row["title"], createdAt: row["createdAt"])
    }
    private static func promiseEvent(_ row: Row) -> PromiseEvent? {
        guard let promiseID = UUID(uuidString: row["promiseID"]), let kind = PromiseEventKind(rawValue: row["kind"]) else { return nil }
        return PromiseEvent(id: row["id"], eventID: row["eventID"] ?? "", promiseID: promiseID, kind: kind, agent: row["agent"], field: row["field"], oldValue: row["oldValue"],
                            newValue: row["newValue"], cardID: (row["cardID"] as String?).flatMap(UUID.init(uuidString:)), quote: row["quote"],
                            quoteAt: row["quoteAt"], quoteSpeaker: row["quoteSpeaker"], quoteState: quoteState(row),
                            url: row["url"], note: row["note"], createdAt: row["createdAt"])
    }
}

/// List order key: due date ascending with undated last, then newest first, then id.
struct PromiseListKey: Comparable, Codable, Equatable {
    let dueDate: String
    let createdAt: String
    let id: String
    static func < (a: Self, b: Self) -> Bool {
        if a.dueDate != b.dueDate {
            if a.dueDate.isEmpty || b.dueDate.isEmpty { return !a.dueDate.isEmpty }
            return a.dueDate < b.dueDate
        }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id < b.id
    }
}

enum PromiseValidate {
    static func line(_ value: String, field: String, limit: Int = PromiseLimit.text) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.rangeOfCharacter(from: .newlines) == nil, trimmed.count <= limit else {
            throw PromiseError.invalid("\(field) must be one line of at most \(limit) characters.")
        }
        try AgentInput.check(trimmed, field: field, multiline: false)
        return trimmed
    }
    static func title(_ value: String) throws -> String {
        let title = try line(value, field: "title")
        guard !title.isEmpty else { throw PromiseError.invalid("title is blank. Pass a title: one line of at most 200 characters.") }
        return title
    }
    static func description(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= PromiseLimit.description else { throw PromiseError.invalid("description is too long: at most \(PromiseLimit.description) characters.") }
        try AgentInput.check(trimmed, field: "description", multiline: true)
        return trimmed
    }
    /// A quote keeps its words; line breaks become spaces.
    static func quote(_ value: String) throws -> String {
        let quote = value.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard quote.count <= PromiseLimit.quote else { throw PromiseError.invalid("quote is too long: at most \(PromiseLimit.quote) characters.") }
        try AgentInput.check(quote, field: "quote", multiline: false)
        return quote
    }
    static func seconds(_ value: Int) throws {
        guard (0...PromiseLimit.seconds).contains(value) else { throw PromiseError.invalid("Pass at as a second of the recording from 0, like 2905 or \"48:25\".") }
    }
    /// `yyyy-MM-dd` (a real calendar day) or "".
    static func dueDate(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt; formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        guard trimmed.count == 10, let date = formatter.date(from: trimmed), formatter.string(from: date) == trimmed else {
            throw PromiseError.invalid("Pass due as a date YYYY-MM-DD, or an empty string to clear it.")
        }
        return trimmed
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension CardTextTable {
    /// Reassigns or clears `cardID` on promises and their events, recording sync stamps when tracking is active.
    private static func reassignPromiseCard(from: UUID, to: UUID?, in db: Database) throws {
        let track = try AppDatabase.hasSyncItemsTriggers(in: db)
        let affectedPromises = track ? try String.fetchAll(db, sql: "SELECT id FROM promises WHERE cardID = ?", arguments: [from.uuidString]) : []
        let affectedEvents: [(promiseID: String, eventID: String)] = track
            ? try Row.fetchAll(db, sql: "SELECT promiseID, eventID FROM promiseEvents WHERE cardID = ? AND eventID <> ''", arguments: [from.uuidString])
                .map { ($0["promiseID"], $0["eventID"]) }
            : []
        try db.execute(sql: "UPDATE promises SET cardID = ? WHERE cardID = ?", arguments: [to?.uuidString, from.uuidString])
        try db.execute(sql: "UPDATE promiseEvents SET cardID = ? WHERE cardID = ?", arguments: [to?.uuidString, from.uuidString])
        if track {
            let now = Date()
            for promiseID in affectedPromises {
                try AppDatabase.recordSyncItemFieldStamps(kind: ItemSyncKind.promise, id: promiseID, fields: ["cardID"], at: now, in: db)
            }
            for (promiseID, eventID) in affectedEvents {
                try AppDatabase.recordSyncItemFieldStamps(
                    kind: ItemSyncKind.promise,
                    id: promiseID,
                    fields: [ItemSyncStore.childStampKey("events", rowID: eventID, field: "cardID")],
                    at: now,
                    in: db
                )
            }
        }
    }

    /// Promises and their history follow the card to its recording; erasing a
    /// card keeps the promise and its quote without a meeting. Erasing all local
    /// content never touches promises (like People).
    static let promises = CardTextTable(name: "promises", move: { db, from, to in
        try reassignPromiseCard(from: from, to: to, in: db)
    }, erasingDocuments: { db, id in
        try reassignPromiseCard(from: id, to: nil, in: db)
        return []
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM promises WHERE cardID = ?)", arguments: [id.uuidString]) ?? false
    }, eraseAll: { _ in })
}
