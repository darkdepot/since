import Foundation
import GRDB

// Promise comments (Linear-style issue comments with one level of replies).
// A comment is a row in `promiseComments`; a reply points at its top-level
// comment through `parentID`. Deleting is real: a comment takes its replies
// (trigger), a promise takes its comments (trigger). The owner writes and
// deletes in the app; an agent creates and edits only its own comments.

public enum PromiseCommentAuthor: String, Codable, Sendable { case owner, agent }

public struct PromiseComment: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let promiseID: UUID
    /// The top-level comment this replies to; nil for a top-level comment.
    public let parentID: UUID?
    public let author: PromiseCommentAuthor
    /// "" for the owner.
    public let agentName: String
    /// Markdown.
    public let body: String
    public let createdAt: String
    public let updatedAt: String
    public init(id: UUID = UUID(), promiseID: UUID, parentID: UUID? = nil, author: PromiseCommentAuthor, agentName: String = "",
                body: String, createdAt: String, updatedAt: String? = nil) {
        self.id = id; self.promiseID = promiseID; self.parentID = parentID; self.author = author
        self.agentName = author == .agent ? agentName : ""; self.body = body; self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
    public var isAgent: Bool { author == .agent }
    public var isEdited: Bool { updatedAt != createdAt }
    public var created: Date { PlaudTime.parseUTC(createdAt) ?? .distantPast }
    public var updated: Date { PlaudTime.parseUTC(updatedAt) ?? created }
    /// Whether `actor` wrote it: the owner, or the agent with this name.
    public func isOwn(by actor: PromiseActor) -> Bool {
        switch actor {
        case .owner: author == .owner
        case .agent(let name): author == .agent && agentName == name
        }
    }
}

/// A top-level comment with its replies, oldest first.
public struct PromiseCommentThread: Equatable, Sendable, Identifiable {
    public let comment: PromiseComment
    public let replies: [PromiseComment]
    public var id: UUID { comment.id }
    /// Comments of one promise (stored order) → threads by the top-level comment's time.
    /// Any reply whose parent comment was concurrently deleted stays visible as its own thread.
    public static func threads(_ comments: [PromiseComment]) -> [PromiseCommentThread] {
        // Same-millisecond writes keep the order they came in (the database's rowid order).
        let ordered = comments.enumerated().sorted { ($0.element.createdAt, $0.offset) < ($1.element.createdAt, $1.offset) }.map(\.element)
        let rootIDs = Set(ordered.filter { $0.parentID == nil }.map(\.id))
        let replies = Dictionary(grouping: ordered.filter { $0.parentID.map(rootIDs.contains) == true }, by: { $0.parentID! })
        return ordered
            .filter { $0.parentID == nil || !rootIDs.contains($0.parentID!) }
            .map { PromiseCommentThread(comment: $0, replies: replies[$0.id] ?? []) }
    }
}

public enum PromiseCommentError: LocalizedError, Equatable {
    case notFound
    case notOwn
    case invalid(String)
    public var code: String {
        switch self {
        case .notFound: "comment_not_found"
        case .notOwn: "not_own_comment"
        case .invalid: "invalid_request"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notFound: "Comment not found. Read get_promise again and pass an id from its comments."
        case .notOwn: "This is not your comment: an agent edits only its own comments. To answer it, create a reply with replyTo."
        case .invalid(let message): message
        }
    }
}

enum PromiseCommentLimit {
    static let body = 10_000
}

extension AppDatabase {
    static func registerPromiseCommentsMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v16-promise-comments") { db in
            // Forward only, starts empty. One level of replies (parentID is a top-level
            // comment of the same promise); deleting a comment or a promise deletes the rest.
            try db.execute(sql: """
                CREATE TABLE promiseComments (
                    id TEXT PRIMARY KEY NOT NULL,
                    promiseID TEXT NOT NULL,
                    parentID TEXT,
                    author TEXT NOT NULL CHECK (author IN ('owner', 'agent')),
                    agentName TEXT NOT NULL DEFAULT '',
                    body TEXT NOT NULL,
                    createdAt TEXT NOT NULL,
                    updatedAt TEXT NOT NULL
                ) STRICT;
                CREATE INDEX promiseComments_promise ON promiseComments(promiseID, createdAt);
                CREATE INDEX promiseComments_parent ON promiseComments(parentID);
                CREATE TRIGGER promises_comments_delete AFTER DELETE ON promises BEGIN
                    DELETE FROM promiseComments WHERE promiseID = old.id;
                END;
                CREATE TRIGGER promiseComments_replies_delete AFTER DELETE ON promiseComments BEGIN
                    DELETE FROM promiseComments WHERE parentID = old.id;
                END;
                """)
        }
    }

    // MARK: Reads

    /// One promise's comments and replies, oldest first.
    public func promiseComments(_ promiseID: UUID) throws -> [PromiseComment] {
        try writer.read { try Self.promiseComments(promiseID, in: $0) }
    }
    /// Only this promise's rows: other promises' comments never wake the observer.
    @MainActor public func observePromiseComments(_ promiseID: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                                  onChange: @escaping @MainActor @Sendable ([PromiseComment]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.promiseComments(promiseID, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }

    // MARK: Writes (app and socket)

    /// A comment, or a reply when `replyTo` names a top-level comment of the same promise.
    @discardableResult
    public func addPromiseComment(_ promiseID: UUID, body: String, replyTo: UUID? = nil, by actor: PromiseActor = .owner,
                                  at date: Date = Date()) throws -> PromiseComment {
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            return try Self.addPromiseComment(promiseID, body: body, replyTo: replyTo, by: actor, at: date, recordStamps: trackSync, in: db)
        }
    }
    /// New text for one's own comment; the same text changes nothing.
    @discardableResult
    public func editPromiseComment(_ id: UUID, body: String, by actor: PromiseActor = .owner, at date: Date = Date()) throws -> PromiseComment {
        return try writer.write { db in
            let trackSync = try self.resolveItemSyncTracking(in: db)
            return try Self.editPromiseComment(id, body: body, by: actor, at: date, recordStamps: trackSync, in: db)
        }
    }
    /// Owner only (agents never delete): the comment and its replies.
    public func deletePromiseComment(_ id: UUID) throws {
        try writer.write { db in
            let existing = try Self.requireComment(id, in: db)
            let trackSync = try self.resolveItemSyncTracking(in: db)
            let removedIDs = trackSync
                ? try String.fetchAll(db, sql: "SELECT id FROM promiseComments WHERE id = ? OR parentID = ?", arguments: [id.uuidString, id.uuidString])
                : []
            try db.execute(sql: "DELETE FROM promiseComments WHERE id = ?", arguments: [id.uuidString])
            if trackSync && !removedIDs.isEmpty {
                try Self.pruneSyncItemFieldStamps(
                    kind: ItemSyncKind.promise,
                    id: existing.promiseID.uuidString,
                    prefixes: removedIDs.map { ItemSyncStore.childStampPrefix("comments", rowID: $0) },
                    in: db
                )
            }
        }
    }

    // MARK: Transaction bodies

    static func addPromiseComment(_ promiseID: UUID, body raw: String, replyTo: UUID?, by actor: PromiseActor, at date: Date,
                                  recordStamps: Bool? = nil, in db: Database) throws -> PromiseComment {
        _ = try requirePromise(promiseID, in: db)
        let body = try PromiseCommentValidate.body(raw)
        if let replyTo {
            let parent = try requireComment(replyTo, in: db)
            guard parent.promiseID == promiseID else {
                throw PromiseCommentError.invalid("replyTo is a comment of another promise. Pass the id of a comment of this promise from get_promise comments.")
            }
            guard parent.parentID == nil else {
                throw PromiseCommentError.invalid("Only a top-level comment takes replies: pass the id of the original comment in replyTo (one level of replies, as in Linear).")
            }
        }
        let stamp = timestamp(date)
        let comment = PromiseComment(promiseID: promiseID, parentID: replyTo, author: actor.isAgent ? .agent : .owner,
                                     agentName: actor.name, body: body, createdAt: stamp)
        try db.execute(sql: """
            INSERT INTO promiseComments(id, promiseID, parentID, author, agentName, body, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [comment.id.uuidString, promiseID.uuidString, replyTo?.uuidString, comment.author.rawValue,
                             comment.agentName, body, stamp, stamp])
        if try recordStamps ?? hasSyncItemsTriggers(in: db) {
            let commentID = comment.id.uuidString
            var fields = ["author", "body", "createdAt", "updatedAt"]
            if replyTo != nil { fields.append("parentID") }
            if !comment.agentName.isEmpty { fields.append("agentName") }
            try recordSyncItemFieldStamps(
                kind: ItemSyncKind.promise,
                id: promiseID.uuidString,
                fields: fields.map { ItemSyncStore.childStampKey("comments", rowID: commentID, field: $0) },
                at: date,
                in: db
            )
        }
        return comment
    }
    static func editPromiseComment(_ id: UUID, body raw: String, by actor: PromiseActor, at date: Date,
                                   recordStamps: Bool? = nil, in db: Database) throws -> PromiseComment {
        let current = try requireComment(id, in: db)
        guard current.isOwn(by: actor) else { throw PromiseCommentError.notOwn }
        let body = try PromiseCommentValidate.body(raw)
        guard body != current.body else { return current }
        let stamp = timestamp(date)
        try db.execute(sql: "UPDATE promiseComments SET body = ?, updatedAt = ? WHERE id = ?", arguments: [body, stamp, id.uuidString])
        if try recordStamps ?? hasSyncItemsTriggers(in: db) {
            let commentID = id.uuidString
            try recordSyncItemFieldStamps(
                kind: ItemSyncKind.promise,
                id: current.promiseID.uuidString,
                fields: ["body", "updatedAt"].map { ItemSyncStore.childStampKey("comments", rowID: commentID, field: $0) },
                at: date,
                in: db
            )
        }
        return try requireComment(id, in: db)
    }
    static func requireComment(_ id: UUID, in db: Database) throws -> PromiseComment {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM promiseComments WHERE id = ?", arguments: [id.uuidString]),
              let comment = promiseComment(row) else { throw PromiseCommentError.notFound }
        return comment
    }
    static func promiseComments(_ promiseID: UUID, in db: Database) throws -> [PromiseComment] {
        try Row.fetchAll(db, sql: "SELECT * FROM promiseComments WHERE promiseID = ? ORDER BY createdAt, rowid",
                         arguments: [promiseID.uuidString]).compactMap(promiseComment)
    }
    private static func promiseComment(_ row: Row) -> PromiseComment? {
        guard let id = UUID(uuidString: row["id"]), let promiseID = UUID(uuidString: row["promiseID"]),
              let author = PromiseCommentAuthor(rawValue: row["author"]) else { return nil }
        return PromiseComment(id: id, promiseID: promiseID, parentID: (row["parentID"] as String?).flatMap(UUID.init(uuidString:)),
                              author: author, agentName: row["agentName"], body: row["body"], createdAt: row["createdAt"], updatedAt: row["updatedAt"])
    }
}

enum PromiseCommentValidate {
    /// Markdown kept as written; only surrounding blank space goes.
    static func body(_ value: String) throws -> String {
        let body = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw PromiseCommentError.invalid("body is empty. Pass the comment text in markdown.") }
        guard body.count <= PromiseCommentLimit.body else {
            throw PromiseCommentError.invalid("body is too long: at most \(PromiseCommentLimit.body) characters.")
        }
        try AgentInput.check(body, field: "body", multiline: true)
        return body
    }
}
