import Foundation
import GRDB

/// A meeting document. `meetings` lists card ids in the order they were linked.
public struct MeetingDocument: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let body: String
    /// Storage form: `lucide:<name>` or `emoji:<cluster>`; nil when unset.
    public let icon: String?
    /// Lucide only: preset name or lowercase #rrggbb.
    public let iconColor: String?
    public let revision: Int64
    public let createdAt: String
    public let updatedAt: String
    public let meetings: [UUID]
}

public enum DocumentError: LocalizedError, Equatable {
    case notFound
    case iconColorWithoutLucide
    /// An exact title shared by several documents.
    case ambiguous([MeetingDocument])
    public var code: String {
        switch self {
        case .ambiguous: return "ambiguous"
        case .notFound: return "document_not_found"
        case .iconColorWithoutLucide: return "invalid_request"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: return "Document not found. Find it with list_documents and pass its id."
        case .iconColorWithoutLucide: return "Pass iconColor only with a Lucide icon."
        case .ambiguous(let documents):
            return "\(documents.count) documents have this title. Pass one of these ids: " + documents.map { "\($0.id.uuidString), \($0.updatedAt)" }.joined(separator: "; ")
        }
    }
}

extension AppDatabase {
    /// Versions of replaced bodies stay readable for this long after replacement.
    static let documentVersionLifetime: TimeInterval = 60 * 60

    // MARK: Reads

    public func document(_ id: UUID) throws -> MeetingDocument? {
        try writer.read { try Self.document(id, in: $0) }
    }
    /// The card's documents in link order (position).
    public func documents(forCard id: UUID) throws -> [MeetingDocument] {
        try writer.read { try Self.documents(forCard: id, in: $0) }
    }
    public func allDocuments() throws -> [MeetingDocument] {
        try writer.read { try Self.allDocuments(in: $0) }
    }
    /// A replaced body, while it remains within the version lifetime.
    public func documentVersion(_ id: UUID, revision: Int64) throws -> String? {
        try writer.read {
            try String.fetchOne($0, sql: "SELECT body FROM documentVersions WHERE documentID = ? AND revision = ?",
                                arguments: [id.uuidString, revision])
        }
    }
    static func document(_ id: UUID, in db: Database) throws -> MeetingDocument? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM documents WHERE id = ?", arguments: [id.uuidString]) else { return nil }
        return document(row, meetings: try documentCards(id, in: db))
    }
    static func documents(forCard id: UUID, in db: Database) throws -> [MeetingDocument] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT d.* FROM documentMeetings m JOIN documents d ON d.id = m.documentID
            WHERE m.cardID = ? ORDER BY m.position, m.rowid
            """, arguments: [id.uuidString])
        return try rows.map { row in
            let id: String = row["id"]
            return document(row, meetings: try documentCards(UUID(uuidString: id)!, in: db))
        }
    }
    static func allDocuments(in db: Database) throws -> [MeetingDocument] {
        var cards: [String: [UUID]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT documentID, cardID FROM documentMeetings ORDER BY rowid") {
            if let card = UUID(uuidString: row["cardID"]) { cards[row["documentID"], default: []].append(card) }
        }
        return try Row.fetchAll(db, sql: "SELECT * FROM documents ORDER BY updatedAt DESC, id").map { row in
            document(row, meetings: cards[row["id"]] ?? [])
        }
    }
    private static func documentCards(_ id: UUID, in db: Database) throws -> [UUID] {
        try String.fetchAll(db, sql: "SELECT cardID FROM documentMeetings WHERE documentID = ? ORDER BY rowid",
                            arguments: [id.uuidString]).compactMap(UUID.init(uuidString:))
    }
    private static func document(_ row: Row, meetings: [UUID]) -> MeetingDocument {
        MeetingDocument(id: UUID(uuidString: row["id"])!, title: row["title"], body: row["body"], icon: row["icon"],
                     iconColor: row["iconColor"], revision: row["revision"], createdAt: row["createdAt"],
                     updatedAt: row["updatedAt"], meetings: meetings)
    }

    // MARK: Observation (app)

    /// The card's documents in chip order; follows renames, icons and links.
    /// Metadata only (`body` is empty): an autosave (about once a second while the
    /// owner types) changes revision and updatedAt, which chips never show, so it
    /// is not delivered; the editor owns the open body.
    @MainActor public func observeDocuments(forCard id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                            onChange: @escaping @MainActor @Sendable ([MeetingDocument]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.documentHeaders(forCard: id, in: db) }
            .removeDuplicates { $0.count == $1.count && zip($0, $1).allSatisfy(Self.sameHeader) }
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    /// One document with its cards, metadata only as above; nil once it is deleted.
    @MainActor public func observeDocument(_ id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                           onChange: @escaping @MainActor @Sendable (MeetingDocument?) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.documentHeader(id, in: db) }
            .removeDuplicates { a, b in a == nil ? b == nil : b.map { Self.sameHeader(a!, $0) } ?? false }
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    private static let headerColumns = "d.id, d.title, '' AS body, d.icon, d.iconColor, d.revision, d.createdAt, d.updatedAt"
    static func documentHeaders(forCard id: UUID, in db: Database) throws -> [MeetingDocument] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT \(headerColumns) FROM documentMeetings m JOIN documents d ON d.id = m.documentID
            WHERE m.cardID = ? ORDER BY m.position, m.rowid
            """, arguments: [id.uuidString])
        return try rows.map { row in document(row, meetings: try documentCards(UUID(uuidString: row["id"])!, in: db)) }
    }
    static func documentHeader(_ id: UUID, in db: Database) throws -> MeetingDocument? {
        guard let row = try Row.fetchOne(db, sql: "SELECT \(headerColumns) FROM documents d WHERE d.id = ?", arguments: [id.uuidString]) else { return nil }
        return document(row, meetings: try documentCards(id, in: db))
    }
    /// What chips and the page header show; revision and updatedAt may lag behind.
    private static func sameHeader(_ a: MeetingDocument, _ b: MeetingDocument) -> Bool {
        a.id == b.id && a.title == b.title && a.icon == b.icon && a.iconColor == b.iconColor && a.meetings == b.meetings && a.createdAt == b.createdAt
    }

    /// Icons of every document, for in-text document links; bodies are not read.
    @MainActor func observeDocumentLinkEntries(onError: @escaping @MainActor @Sendable (Error) -> Void,
                                               onChange: @escaping @MainActor @Sendable ([UUID: DocumentLinks.Entry]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in
            var entries: [UUID: DocumentLinks.Entry] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, icon, iconColor FROM documents") {
                guard let id = UUID(uuidString: row["id"]) else { continue }
                entries[id] = .init(icon: row["icon"], iconColor: row["iconColor"])
            }
            return entries
        }.removeDuplicates()
            // Not needed for the first frame (link chips fall back to the default icon).
            .start(in: writer, scheduling: .mainActor, onError: onError, onChange: onChange)
    }

    // MARK: Writes (app only; the helper opens the database read-only)

    /// Creates a document on the card resolved from `meeting` (recording id first).
    @discardableResult
    /// A live calendar event missing from the database is stored first through
    /// `materializing`, the same path header edits and links use.
    public func createDocument(meeting: String, title: String = "", body: String = "", icon: CardIcon? = nil,
                               materializing live: CalendarMeeting? = nil,
                               timeZone: TimeZone = .current, at date: Date = Date()) throws -> MeetingDocument {
        try createDocument(on: .reference(meeting), title: title, body: body, icon: icon, materializing: live, timeZone: timeZone, at: date)
    }
    func createDocument(on target: MeetingWriteTarget, title: String = "", body: String = "", icon: CardIcon? = nil,
                        materializing live: CalendarMeeting?, timeZone: TimeZone, at date: Date = Date()) throws -> MeetingDocument {
        let title = try CardTextLimit.validate(title, field: "title")
        let (iconValue, colorValue) = try Self.documentIcon(icon)
        let color = live == nil ? nil : profileColor()
        return try writer.write { db in
            if let live, let color, case .reference(let reference) = target, live.id.uuidString == reference,
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ? UNION ALL SELECT 1 FROM meetings WHERE id = ?)",
                                 arguments: [live.id.uuidString, live.id.uuidString]) == false {
                try Self.store(live, in: db, profileColor: color)
            }
            let card = try target.resolve(in: db, timeZone: timeZone)
            let id = UUID(), stamp = Self.timestamp(date)
            try db.execute(sql: """
                INSERT INTO documents(id, title, body, icon, iconColor, revision, createdAt, updatedAt)
                VALUES (?, ?, ?, ?, ?, 1, ?, ?)
                """, arguments: [id.uuidString, title, body, iconValue, colorValue, stamp, stamp])
            try Self.linkDocument(id, to: card.id, in: db)
            return try Self.document(id, in: db)!
        }
    }
    /// UPDATE only: a deleted document is never recreated. Changing the body
    /// increments revision and keeps the replaced body as a version for an hour.
    @discardableResult
    public func saveDocumentBody(_ id: UUID, body: String, at date: Date = Date()) throws -> MeetingDocument {
        try writer.write { db in try Self.saveDocumentBody(id, body: body, at: date, in: db) }
    }
    /// Owner autosaves keep a full copy of the replaced body at most every five
    /// minutes, plus the revision an agent wrote (an agent patch can name it);
    /// agent writes always keep one.
    enum VersionPolicy: Sendable {
        case always
        case throttled(agentRevision: Int64?)
    }
    static let ownerVersionInterval: TimeInterval = 5 * 60
    static func saveDocumentBody(_ id: UUID, body: String, at date: Date, versions: VersionPolicy = .always, in db: Database) throws -> MeetingDocument {
        guard let current = try document(id, in: db) else { throw DocumentError.notFound }
        guard current.body != body else { return current }
        let stamp = timestamp(date)
        var keep = true
        if case .throttled(let agentRevision) = versions, current.revision != agentRevision,
           let last = try String.fetchOne(db, sql: "SELECT max(supersededAt) FROM documentVersions WHERE documentID = ?", arguments: [id.uuidString]),
           let lastDate = PlaudTime.parseUTC(last), date.timeIntervalSince(lastDate) < ownerVersionInterval {
            keep = false
        }
        if keep {
            try db.execute(sql: "INSERT OR REPLACE INTO documentVersions(documentID, revision, body, supersededAt) VALUES (?, ?, ?, ?)",
                           arguments: [id.uuidString, current.revision, current.body, stamp])
        }
        try db.execute(sql: "UPDATE documents SET body = ?, revision = revision + 1, updatedAt = ? WHERE id = ?",
                       arguments: [body, stamp, id.uuidString])
        try db.execute(sql: "DELETE FROM documentVersions WHERE supersededAt < ?",
                       arguments: [timestamp(date.addingTimeInterval(-documentVersionLifetime))])
        return try document(id, in: db)!
    }
    /// Title and icon never change revision. Omitted fields stay unchanged; `.clear` removes the icon.
    @discardableResult
    public func updateDocument(_ id: UUID, title: String? = nil, icon: CardIcon? = nil, at date: Date = Date()) throws -> MeetingDocument {
        let title = try title.map { try CardTextLimit.validate($0, field: "title") }
        let iconFields = try icon.map { try Self.documentIcon($0) }
        return try writer.write { db in
            guard let current = try Self.document(id, in: db) else { throw DocumentError.notFound }
            let nextTitle = title ?? current.title
            let nextIcon = iconFields.map { $0.0 } ?? current.icon, nextColor = iconFields.map { $0.1 } ?? current.iconColor
            guard nextTitle != current.title || nextIcon != current.icon || nextColor != current.iconColor else { return current }
            try db.execute(sql: "UPDATE documents SET title = ?, icon = ?, iconColor = ?, updatedAt = ? WHERE id = ?",
                           arguments: [nextTitle, nextIcon, nextColor, Self.timestamp(date), id.uuidString])
            return try Self.document(id, in: db)!
        }
    }
    /// Links the document to another card; an existing link keeps its position.
    @discardableResult
    public func attachDocument(_ id: UUID, toMeeting meeting: String, timeZone: TimeZone = .current) throws -> MeetingDocument {
        try writer.write { db in
            guard try Self.document(id, in: db) != nil else { throw DocumentError.notFound }
            let card = try MeetingCardResolver.resolve(meeting, timeZone: timeZone, in: db)
            try Self.linkDocument(id, to: card.id, in: db)
            return try Self.document(id, in: db)!
        }
    }
    /// Removes one card link. Returns true when it was the last link and the document was deleted.
    @discardableResult
    public func detachDocument(_ id: UUID, fromCard card: UUID) throws -> Bool {
        try writer.write { db in
            guard try Self.document(id, in: db) != nil else { throw DocumentError.notFound }
            try db.execute(sql: "DELETE FROM documentMeetings WHERE documentID = ? AND cardID = ?", arguments: [id.uuidString, card.uuidString])
            return try Self.deleteUnlinkedDocuments([id], in: db).contains(id)
        }
    }
    public func deleteDocument(_ id: UUID) throws {
        try writer.write { db in
            guard try Self.document(id, in: db) != nil else { throw DocumentError.notFound }
            try Self.deleteDocuments([id], in: db)
        }
    }

    // MARK: Helpers

    static func linkDocument(_ id: UUID, to card: UUID, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO documentMeetings(documentID, cardID, position)
            SELECT ?, ?, coalesce(max(position), 0) + 1 FROM documentMeetings WHERE cardID = ?
            ON CONFLICT(documentID, cardID) DO NOTHING
            """, arguments: [id.uuidString, card.uuidString, card.uuidString])
    }
    @discardableResult
    static func deleteUnlinkedDocuments(_ ids: [UUID], in db: Database) throws -> Set<UUID> {
        var deleted = Set<UUID>()
        for id in ids where try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM documentMeetings WHERE documentID = ?)", arguments: [id.uuidString]) == false {
            deleted.insert(id)
        }
        try deleteDocuments(Array(deleted), in: db)
        return deleted
    }
    private static func deleteDocuments(_ ids: [UUID], in db: Database) throws {
        for id in ids {
            try db.execute(sql: "DELETE FROM documentMeetings WHERE documentID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM documentVersions WHERE documentID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM documents WHERE id = ?", arguments: [id.uuidString])
        }
    }
    static func documentIcon(_ icon: CardIcon?) throws -> (String?, String?) {
        switch icon {
        case nil, .clear?: return (nil, nil)
        case .lucide(let name, let color)?: return ("lucide:\(name)", color?.rawValue)
        case .emoji(let cluster)?: return ("emoji:\(cluster)", nil)
        case .recolorLucide?: throw DocumentError.iconColorWithoutLucide
        }
    }
}

extension CardTextTable {
    /// Links move to the recording without duplicates and keep their order after
    /// the documents it already has. Erasing a card deletes documents left without links.
    static let documents = CardTextTable(name: "documents", move: { db, from, to in
        try db.execute(sql: """
            DELETE FROM documentMeetings WHERE cardID = ?
              AND documentID IN (SELECT documentID FROM documentMeetings WHERE cardID = ?)
            """, arguments: [from.uuidString, to.uuidString])
        let moving = try Int64.fetchAll(db, sql: "SELECT rowid FROM documentMeetings WHERE cardID = ? ORDER BY position, rowid", arguments: [from.uuidString])
        let base = try Int64.fetchOne(db, sql: "SELECT coalesce(max(position), 0) FROM documentMeetings WHERE cardID = ?", arguments: [to.uuidString]) ?? 0
        for (offset, rowid) in moving.enumerated() {
            try db.execute(sql: "UPDATE documentMeetings SET cardID = ?, position = ? WHERE rowid = ?",
                           arguments: [to.uuidString, base + Int64(offset) + 1, rowid])
        }
    }, erasingDocuments: { db, id in
        let linked = try String.fetchAll(db, sql: "SELECT documentID FROM documentMeetings WHERE cardID = ?", arguments: [id.uuidString]).compactMap(UUID.init(uuidString:))
        try db.execute(sql: "DELETE FROM documentMeetings WHERE cardID = ?", arguments: [id.uuidString])
        return try AppDatabase.deleteUnlinkedDocuments(linked, in: db)
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM documentMeetings WHERE cardID = ?)", arguments: [id.uuidString]) ?? false
    }, eraseAll: { db in
        try db.execute(sql: "DELETE FROM documentMeetings; DELETE FROM documentVersions; DELETE FROM documents;")
    })
}
