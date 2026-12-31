import Foundation
import GRDB

/// IDs are persisted; keep the palette and its order stable.
public enum NoteTileColor: String, CaseIterable, Sendable {
    case gray, slate, indigo, blue, teal, green, yellow, purple, red
}

/// The icon has its own color; card tiles and random assignment remain presets.
/// Construction validates the entire value so every writer stores the same form.
public struct NoteIconColor: RawRepresentable, Hashable, Sendable {
    public static let pattern = "^(gray|slate|indigo|blue|teal|green|yellow|purple|red|#[0-9A-Fa-f]{6})$"
    public let rawValue: String
    public init(_ preset: NoteTileColor) { rawValue = preset.rawValue }
    public init?(rawValue: String) {
        // Matching the complete range also rejects a trailing newline (regex $ alone does not).
        guard rawValue.range(of: Self.pattern, options: .regularExpression) == rawValue.startIndex..<rawValue.endIndex else { return nil }
        self.rawValue = rawValue.lowercased()
    }
    public var preset: NoteTileColor? { NoteTileColor(rawValue: rawValue) }
    public static let gray = Self(.gray), slate = Self(.slate), indigo = Self(.indigo), blue = Self(.blue),
        teal = Self(.teal), green = Self(.green), yellow = Self(.yellow), purple = Self(.purple), red = Self(.red)
}

public struct NoteProfile: Equatable, Sendable {
    public let id: UUID
    public let tileColor: NoteTileColor
    public let description: String?
    public let descriptionSeq: Int64
    public let icon: String?
    public let iconSeq: Int64
}

/// Catalog/emoji validation belongs to the callers sharing the bundled catalogs.
public enum CardIcon: Equatable, Sendable {
    case lucide(String, color: NoteIconColor? = nil)
    /// UI color completion patches the current stored Lucide, never a captured name.
    /// An identified picker cannot apply a late completion to another card.
    case recolorLucide(NoteIconColor, ownerID: UUID? = nil)
    case emoji(String)
    case clear
}

public enum CardUpdateError: LocalizedError, Equatable {
    case invalidField(String)
    public var code: String { "invalid_request" }
    public var errorDescription: String? {
        switch self {
        case .invalidField(let field): return "\(field) must be one line of at most 200 characters."
        }
    }
}

/// Card title and description count extended grapheme clusters independently.
enum CardTextLimit {
    static let maximum = 200
    static func allows(_ value: String) -> Bool { value.count <= maximum }
    static func validate(_ value: String, field: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.rangeOfCharacter(from: .newlines) == nil, allows(trimmed) else {
            throw CardUpdateError.invalidField(field)
        }
        try AgentInput.check(trimmed, field: field, multiline: false)
        return trimmed
    }
}

extension AppDatabase {
    /// Resolves calendar aliases and writes all supplied fields in one SQLite transaction.
    /// A live calendar event must be materialized by the caller as CalendarMeeting(event:).
    @discardableResult public func updateCard(_ id: UUID, title: String? = nil, description: String? = nil,
                                              icon: CardIcon? = nil, materializing meeting: CalendarMeeting? = nil) throws -> NoteFeedItem {
        try updateCard(.reference(id.uuidString), title: title, description: description, icon: icon, materializing: meeting)
    }
    @discardableResult func updateCard(_ target: MeetingWriteTarget, title: String? = nil, description: String? = nil,
                                       icon: CardIcon? = nil, materializing meeting: CalendarMeeting?) throws -> NoteFeedItem {
        let title = try title.map { try Self.validatedCardText($0, field: "title") }
        let description = try description.map { try Self.validatedCardText($0, field: "description") }
        let (result, syncDirty) = try writer.write { db -> (NoteFeedItem, Bool) in
            var dirty = false
            let item = try writeCard(target, title: title, description: description, icon: icon, materializing: meeting, syncDirty: &dirty, in: db)
            return (item, dirty)
        }
        if syncDirty { notifySyncDirty() }
        return result
    }
    /// The body of `updateCard` inside the caller's write transaction; title and
    /// description are already validated.
    func writeCard(_ target: MeetingWriteTarget, title: String?, description: String?, icon: CardIcon?, materializing meeting: CalendarMeeting?,
                   in db: Database) throws -> NoteFeedItem {
        var ignoredDirty = false
        return try writeCard(target, title: title, description: description, icon: icon, materializing: meeting, syncDirty: &ignoredDirty, in: db)
    }
    func writeCard(_ target: MeetingWriteTarget, title: String?, description: String?, icon: CardIcon?, materializing meeting: CalendarMeeting?,
                   syncDirty: inout Bool, in db: Database) throws -> NoteFeedItem {
        if let meeting, case .reference(let reference) = target, meeting.id.uuidString == reference,
           try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM notes WHERE id = ? UNION ALL SELECT 1 FROM meetings WHERE id = ?)",
                             arguments: [reference, reference]) == false {
            if title == nil, description == nil, case .recolorLucide(_, _)? = icon {
                // A pending palette choice cannot create an icon or a live card.
                return NoteFeedItem(recording: nil, meeting: meeting)
            }
            try Self.store(meeting, in: db, profileColor: profileColor())
        }
        let card = try target.resolve(in: db)
        let value: String?
        switch icon {
        case .lucide(let name, let color)?: value = "lucide:\(name):\((color ?? NoteIconColor(card.tileColor)).rawValue)"
        case .recolorLucide(let color, let ownerID)?:
            // Resolve the name inside this same write transaction. A live
            // MCP/owner edit may be newer than the mounted picker's value.
            let parts = (card.icon ?? "").split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if (ownerID == nil || ownerID == card.id),
               (parts.count == 2 || parts.count == 3), parts[0] == "lucide", !parts[1].isEmpty {
                let requested = "lucide:\(parts[1]):\(color.rawValue)"
                // Deduplicate against the current row, never a UI snapshot.
                value = requested == card.icon ? nil : requested
            } else { value = nil } // Do not undo a newer emoji or Reset.
        case .emoji(let cluster)?: value = "emoji:\(cluster)"
        case .clear?: value = ""
        case nil: value = nil
        }
        if let title {
            let previousTitle = try String.fetchOne(db, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [card.id.uuidString])
            try Self.storeTitle(title, seq: Self.nextWriteSequence(in: db), for: card.id, in: db)
            if previousTitle != title {
                if try Self.markOwnSyncMeetingDirty(card.id, at: syncClock(), in: db) {
                    syncDirty = true
                }
            }
        }
        if description != nil || value != nil {
            try Self.ensureProfile(card.id, color: card.tileColor, in: db)
        }
        if let description {
            try db.execute(sql: "UPDATE noteProfiles SET description = ?, descriptionSeq = ? WHERE id = ?",
                           arguments: [description, Self.nextWriteSequence(in: db), card.id.uuidString])
        }
        if let value {
            try db.execute(sql: "UPDATE noteProfiles SET icon = ?, iconSeq = ? WHERE id = ?",
                           arguments: [value, Self.nextWriteSequence(in: db), card.id.uuidString])
        }
        return try target.resolve(in: db)
    }

    private static func validatedCardText(_ value: String, field: String) throws -> String {
        try CardTextLimit.validate(value, field: field)
    }
    static func nextWriteSequence(in db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "UPDATE writeCounter SET value = value + 1 WHERE id = 1 RETURNING value")!
    }
    static func storeTitle(_ title: String, seq: Int64, for id: UUID, in db: Database) throws {
        // Use UPDATE on conflicts: REPLACE could fire delete triggers and lose metadata.
        try db.execute(sql: """
            INSERT INTO noteTitles(id, title, seq) VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET title = excluded.title, seq = excluded.seq
            """, arguments: [id.uuidString, title, seq])
    }
    static func ensureProfile(_ id: UUID, color: NoteTileColor, in db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO noteProfiles(id, tileColor) VALUES (?, ?)", arguments: [id.uuidString, color.rawValue])
    }
    static func profiles(for ids: [UUID], in db: Database) throws -> [UUID: NoteProfile] {
        var result: [UUID: NoteProfile] = [:]
        for offset in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[offset..<min(offset + 500, ids.count)]
            let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT * FROM noteProfiles WHERE id IN (\(marks))", arguments: StatementArguments(batch.map(\.uuidString))) {
                guard let id = UUID(uuidString: row["id"]) else { continue }
                result[id] = NoteProfile(id: id, tileColor: NoteTileColor(rawValue: row["tileColor"]) ?? .gray,
                                         description: row["description"], descriptionSeq: row["descriptionSeq"], icon: row["icon"], iconSeq: row["iconSeq"])
            }
        }
        return result
    }
    static func titles(for ids: [UUID], in db: Database) throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for offset in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[offset..<min(offset + 500, ids.count)]
            let marks = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, title FROM noteTitles WHERE id IN (\(marks))", arguments: StatementArguments(batch.map(\.uuidString))) {
                if let id = UUID(uuidString: row["id"]) { result[id] = row["title"] }
            }
        }
        return result
    }
}

extension CardTextTable {
    static let profiles = CardTextTable(name: "noteProfiles", move: { db, from, to in
        // The recording owns its color forever; only field values and sequences move.
        for (field, sequence) in [("description", "descriptionSeq"), ("icon", "iconSeq")] {
            try db.execute(sql: """
                UPDATE noteProfiles AS target SET
                    \(field) = source.\(field), \(sequence) = source.\(sequence)
                FROM noteProfiles AS source
                WHERE target.id = ? AND source.id = ? AND source.\(field) IS NOT NULL
                  AND (target.\(field) IS NULL OR source.\(sequence) > target.\(sequence));
                """, arguments: [to.uuidString, from.uuidString])
        }
        try db.execute(sql: "UPDATE noteProfiles SET description = NULL, descriptionSeq = 0, icon = NULL, iconSeq = 0 WHERE id = ?", arguments: [from.uuidString])
    }, erase: { db, id in
        try db.execute(sql: "DELETE FROM noteProfiles WHERE id = ?", arguments: [id.uuidString])
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM noteProfiles WHERE id = ? AND (coalesce(description, '') <> '' OR coalesce(icon, '') <> ''))", arguments: [id.uuidString]) ?? false
    })

    static let titles = CardTextTable(name: "noteTitles", move: { db, from, to in
        if let source = try Row.fetchOne(db, sql: "SELECT title, seq FROM noteTitles WHERE id = ?", arguments: [from.uuidString]) {
            let target = try Row.fetchOne(db, sql: "SELECT seq FROM noteTitles WHERE id = ?", arguments: [to.uuidString])
            // Legacy seq-zero ties prefer the recording; an absent row loses to any title.
            if target == nil || source["seq"] as Int64 > target!["seq"] as Int64 {
                try AppDatabase.storeTitle(source["title"], seq: source["seq"], for: to, in: db)
            }
            try db.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [from.uuidString])
        }
    }, erase: { db, id in
        try db.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [id.uuidString])
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM noteTitles WHERE id = ? AND title <> '')", arguments: [id.uuidString]) ?? false
    })
}
