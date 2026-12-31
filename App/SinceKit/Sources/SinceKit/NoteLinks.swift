import Foundation
import GRDB
import Darwin

public struct NoteLink: Equatable, Hashable, Sendable {
    public let id: UUID
    public let cardID: UUID
    public let url: String
    public let urlKey: String
    public let title: String
    public let createdAt: String
}

public struct SavedNoteLink: Equatable, Sendable {
    public let link: NoteLink
    public let created: Bool
}

public enum NoteLinkError: LocalizedError, Equatable {
    case unsupportedScheme, invalid, invalidWebAddress, duplicate, notFound
    /// The field that is wrong, not a generic "invalid".
    case urlTooLong, titleTooLong, titleNotOneLine
    /// An edit onto a URL another link of the card already has.
    case exists(UUID)
    /// The agent code: link_not_found, link_exists or invalid_request.
    public var code: String {
        switch self {
        case .notFound: return "link_not_found"
        case .exists: return "link_exists"
        default: return "invalid_request"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme: return "Only http and https links can be added"
        case .invalid: return "Enter a valid link"
        case .invalidWebAddress: return "Enter a valid web address"
        case .duplicate: return "This link is already there."
        case .exists(let id): return "Another link of this meeting already has this URL (id \(id.uuidString)). Edit or delete that link instead."
        case .urlTooLong: return "url is too long: at most 2048 characters."
        case .titleTooLong: return "title is too long: at most 200 characters."
        case .titleNotOneLine: return "title must be one line without control characters."
        case .notFound: return "Link not found. Read the links again with get_meeting (meeting) or get_promise (promise)."
        }
    }
}

public struct NormalizedNoteLink: Equatable, Sendable {
    public let url: String
    public let urlKey: String

    /// Shared by the owner UI and the app-side agent operations. Never requests a page.
    public static func normalize(_ input: String, title: String = "", savedURL: String? = nil) throws -> Self {
        var url = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = url.range(of: "^[a-z][a-z0-9+.-]*:", options: [.regularExpression, .caseInsensitive])
        let hostPort = url.range(of: "^[a-z0-9.-]+:[0-9]+(?:[/?#]|$)", options: [.regularExpression, .caseInsensitive]) != nil
        if let scheme, !hostPort {
            let name = url[scheme].dropLast().lowercased()
            guard name == "http" || name == "https" else { throw NoteLinkError.unsupportedScheme }
        } else { url = "https://" + url }
        // Encode only non-ASCII for validation; leave existing percent escapes
        // untouched so malformed escapes still fail. Store and key the raw URL.
        let ascii = CharacterSet(charactersIn: "\u{0}"..."\u{7F}")
        guard url.count <= 2048 else { throw NoteLinkError.urlTooLong }
        guard title.count <= 200 else { throw NoteLinkError.titleTooLong }
        guard AgentInput.controlCharacter(in: title, multiline: false) == nil, title.rangeOfCharacter(from: .newlines) == nil else {
            throw NoteLinkError.titleNotOneLine
        }
        guard !url.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.properties.generalCategory == .control }),
              let validationURL = url.addingPercentEncoding(withAllowedCharacters: ascii),
              let components = URLComponents(string: validationURL, encodingInvalidCharacters: false),
              let host = components.host, !host.isEmpty, components.url != nil,
              components.user == nil, components.password == nil,
              components.port.map({ (0...65535).contains($0) }) ?? true,
              let delimiter = url.range(of: "://") else { throw NoteLinkError.invalid }
        // Only unchanged stored addresses retain the original host validation.
        // This also lets the agent validate a response containing an older link.
        if url != savedURL {
            let domain = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            var address = in_addr()
            guard domain.contains("."), domain != "localhost", !domain.contains(":"),
                  inet_aton(domain, &address) == 0 else { throw NoteLinkError.invalidWebAddress }
        }
        let authorityEnd = url[delimiter.upperBound...].firstIndex(where: { "/?#".contains($0) }) ?? url.endIndex
        let suffix = url[authorityEnd...]
        let pathEnd = suffix.firstIndex(where: { "?#".contains($0) }) ?? url.endIndex
        var path = String(url[authorityEnd..<pathEnd])
        if path.hasSuffix("/") { path.removeLast() }
        let key = url[..<delimiter.lowerBound].lowercased() + "://"
            + url[delimiter.upperBound..<authorityEnd].lowercased() + path + url[pathEnd...]
        return Self(url: url, urlKey: key)
    }
}

extension MeetDatabase {
    public func links(for id: UUID) throws -> [NoteLink] {
        try writer.read { try Self.links(for: id, in: $0) }
    }
    static func links(for id: UUID, in db: Database) throws -> [NoteLink] {
        try Row.fetchAll(db, sql: "SELECT * FROM noteLinks WHERE cardID = ? ORDER BY createdAt, rowid", arguments: [id.uuidString]).map(Self.noteLink)
    }
    @MainActor public func observeLinks(for id: UUID, onError: @escaping @MainActor @Sendable (Error) -> Void,
                                        onChange: @escaping @MainActor @Sendable ([NoteLink]) -> Void) -> AnyDatabaseCancellable {
        ValueObservation.tracking { db in try Self.links(for: id, in: db) }.removeDuplicates()
            .start(in: writer, scheduling: .immediate, onError: onError, onChange: onChange)
    }
    @MainActor @discardableResult public func addLink(meeting: String, url: String, title: String = "", timeZone: TimeZone = .current) async throws -> SavedNoteLink {
        try await addLink(to: .reference(meeting), url: url, title: title, timeZone: timeZone)
    }
    @MainActor func addLink(to target: MeetingWriteTarget, url: String, title: String, timeZone: TimeZone) async throws -> SavedNoteLink {
        let normalized = try NormalizedNoteLink.normalize(url, title: title)
        return try await writer.write { db in
            let card = try target.resolve(in: db, timeZone: timeZone)
            if let old = try Row.fetchOne(db, sql: "SELECT * FROM noteLinks WHERE cardID = ? AND urlKey = ?", arguments: [card.id.uuidString, normalized.urlKey]) {
                return SavedNoteLink(link: Self.noteLink(old), created: false)
            }
            let last = try String.fetchOne(db, sql: "SELECT createdAt FROM noteLinks WHERE cardID = ? ORDER BY createdAt DESC, rowid DESC LIMIT 1", arguments: [card.id.uuidString])
            // Advance the stored millisecond, even when the clock moves backwards.
            let date = max(Date(), (last.flatMap(PlaudTime.parseUTC) ?? .distantPast).addingTimeInterval(0.001))
            let link = NoteLink(id: UUID(), cardID: card.id, url: normalized.url, urlKey: normalized.urlKey, title: title, createdAt: Self.timestamp(date))
            try db.execute(sql: "INSERT INTO noteLinks(id, cardID, url, urlKey, title, createdAt) VALUES (?, ?, ?, ?, ?, ?)", arguments: [link.id.uuidString, link.cardID.uuidString, link.url, link.urlKey, link.title, link.createdAt])
            return SavedNoteLink(link: link, created: true)
        }
    }
    @MainActor @discardableResult public func updateLink(id: UUID, url: String? = nil, title: String? = nil) async throws -> SavedNoteLink {
        try await writer.write { db in
            let old = try Self.link(id, in: db)
            let normalized = try NormalizedNoteLink.normalize(url ?? old.url, title: title ?? old.title, savedURL: old.url)
            if let other = try String.fetchOne(db, sql: "SELECT id FROM noteLinks WHERE cardID = ? AND urlKey = ? AND id <> ?", arguments: [old.cardID.uuidString, normalized.urlKey, id.uuidString]) {
                throw UUID(uuidString: other).map(NoteLinkError.exists) ?? NoteLinkError.duplicate
            }
            let link = NoteLink(id: old.id, cardID: old.cardID, url: normalized.url, urlKey: normalized.urlKey, title: title ?? old.title, createdAt: old.createdAt)
            try db.execute(sql: "UPDATE noteLinks SET url = ?, urlKey = ?, title = ? WHERE id = ?", arguments: [link.url, link.urlKey, link.title, id.uuidString])
            return SavedNoteLink(link: link, created: false)
        }
    }
    @MainActor public func deleteLink(id: UUID) async throws {
        try await writer.write { db in
            let link = try Self.link(id, in: db)
            try db.execute(sql: "DELETE FROM noteLinks WHERE id = ? AND cardID = ?", arguments: [link.id.uuidString, link.cardID.uuidString])
        }
    }
    static func link(_ id: UUID, in db: Database) throws -> NoteLink {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM noteLinks WHERE id = ?", arguments: [id.uuidString]) else { throw NoteLinkError.notFound }
        return noteLink(row)
    }
    private static func noteLink(_ row: Row) -> NoteLink {
        NoteLink(id: UUID(uuidString: row["id"])!, cardID: UUID(uuidString: row["cardID"])!, url: row["url"], urlKey: row["urlKey"], title: row["title"], createdAt: row["createdAt"])
    }
}

extension CardTextTable {
    static let links = CardTextTable(name: "noteLinks", move: { db, from, to in
        try db.execute(sql: "DELETE FROM noteLinks WHERE cardID = ? AND urlKey IN (SELECT urlKey FROM noteLinks WHERE cardID = ?)", arguments: [from.uuidString, to.uuidString])
        try db.execute(sql: "UPDATE noteLinks SET cardID = ? WHERE cardID = ?", arguments: [to.uuidString, from.uuidString])
    }, erase: { db, id in
        try db.execute(sql: "DELETE FROM noteLinks WHERE cardID = ?", arguments: [id.uuidString])
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM noteLinks WHERE cardID = ?)", arguments: [id.uuidString]) ?? false
    })
}
