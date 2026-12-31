import Foundation
import GRDB

/// save_promise_comment arguments, validated identically by the helper and the app.
/// Create: `promise` (id or exact title), `body`, optional `replyTo`. Edit: `id` and `body`.
struct PromiseCommentSave {
    static let fields: Set<String> = ["id", "promise", "body", "replyTo"]
    var id: UUID?
    var promise: String?
    var body: String
    var replyTo: UUID?

    init(_ args: [String: Any]) throws {
        guard Set(args.keys).isSubset(of: Self.fields) else {
            throw PromiseCommentError.invalid("Use only the save_promise_comment arguments: promise, body and replyTo to create, or id and body to edit.")
        }
        func string(_ key: String) throws -> String? {
            guard let value = args[key] else { return nil }
            guard let string = value as? String else { throw PromiseCommentError.invalid("Pass \(key) as a string; null is invalid.") }
            return string
        }
        func uuid(_ key: String, _ hint: String) throws -> UUID? {
            guard let raw = try string(key) else { return nil }
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else { throw PromiseCommentError.invalid("Pass \(key) as \(hint)") }
            return id
        }
        id = try uuid("id", "the comment id (a UUID from get_promise comments).")
        replyTo = try uuid("replyTo", "the id of a top-level comment (a UUID from get_promise comments).")
        promise = try string("promise")
        body = try PromiseCommentValidate.body(try string("body") ?? "")
        if id != nil {
            guard promise == nil, replyTo == nil else {
                throw PromiseCommentError.invalid("To edit pass only id and body: promise and replyTo are set on create.")
            }
        } else {
            guard let promise, !promise.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw PromiseCommentError.invalid("To create pass promise (an id or exact title from list_promises) and body; to edit your own comment pass id and body.")
            }
        }
    }
}

extension MeetDatabase {
    /// The agent's save_promise_comment in one transaction.
    func saveAgentPromiseComment(_ save: PromiseCommentSave, agent: String, at date: Date = Date()) throws -> (comment: PromiseComment, created: Bool) {
        let actor = PromiseActor.agent(PromiseActor.agentName(agent))
        return try writer.write { db in
            if let id = save.id { return (try Self.editPromiseComment(id, body: save.body, by: actor, at: date, in: db), false) }
            let promiseID = try Self.resolvePromise(save.promise ?? "", in: db)
            return (try Self.addPromiseComment(promiseID, body: save.body, replyTo: save.replyTo, by: actor, at: date, in: db), true)
        }
    }
    /// A promise id, or an exact case-insensitive title (several → ambiguous), as get_promise reads it.
    static func resolvePromise(_ reference: String, in db: Database) throws -> UUID {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: trimmed) { return try requirePromise(id, in: db).id }
        let matches = try Row.fetchAll(db, sql: promiseSelect).compactMap(promiseRecord)
            .filter { MeetMCPServer.sameTitle($0.title, trimmed) }.sorted(by: listOrder)
        guard let first = matches.first else { throw PromiseError.notFound }
        guard matches.count == 1 else { throw PromiseError.ambiguous(matches) }
        return first.id
    }
}

extension MeetingJSON {
    /// One comment as get_promise and save_promise_comment return it.
    static func promiseComment(_ comment: PromiseComment) -> [String: Any] {
        var row: [String: Any] = ["id": comment.id.uuidString, "author": comment.author.rawValue, "body": comment.body,
                                  "createdAt": comment.createdAt, "updatedAt": comment.updatedAt]
        if comment.isAgent { row["agentName"] = comment.agentName }
        if let parent = comment.parentID { row["replyTo"] = parent.uuidString }
        return row
    }
    /// get_promise `comments`: top-level comments oldest first, each with `replies`.
    static func promiseComments(_ comments: [PromiseComment]) -> [[String: Any]] {
        PromiseCommentThread.threads(comments).map { thread in
            var row = promiseComment(thread.comment)
            row["replies"] = thread.replies.map(promiseComment)
            return row
        }
    }
}

extension MeetMCPServer {
    static let promiseCommentTools: [[String: Any]] = [
        tool("save_promise_comment", "Create or edit a comment on a promise, like a Linear issue comment; requires running Since. Without id: create with promise (id, or exact title from list_promises) and body (markdown). replyTo (a top-level comment id from get_promise comments) makes a reply; there is one level of replies, so a reply to a reply returns invalid_request. With id and body: edit only a comment you wrote (same agent name); someone else's returns not_own_comment, an unknown id comment_not_found. Agents never delete comments. Your name is the author (--agent in the helper arguments, else your MCP client name, at most 40 characters, case-sensitive; without either it is Agent). The name is not a secret: clients with the same name share one identity and can edit each other's comments, and every unnamed client is Agent, so set --agent per agent. The owner sees it at once in the open promise. Returns the comment (id, author, agentName, body, createdAt, updatedAt, replyTo) with promiseId and created. On outcome_unknown read get_promise comments before retrying: a repeated create adds a second comment.", [
            "promise": ["type": "string", "description": "Create: promise id or exact title."],
            "body": ["type": "string", "minLength": 1, "maxLength": PromiseCommentLimit.body, "description": "Markdown: bold, italic, links, lists, code."],
            "replyTo": ["type": "string", "format": "uuid", "description": "Create: a top-level comment id to reply to."],
            "id": ["type": "string", "format": "uuid", "description": "Edit: id of your own comment; omit to create."]
        ], required: ["body"], readOnly: false, destructive: false, idempotent: false)
    ]
}
