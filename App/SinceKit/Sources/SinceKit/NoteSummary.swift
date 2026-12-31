import Foundation
import GRDB

public struct NoteSummary: Equatable, Hashable, Sendable {
    public let id: UUID
    public let body: String
    public let writtenAt: String
    public var hasContent: Bool { !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var writtenDate: Date? { PlaudTime.parseUTC(writtenAt) }
}

extension MeetDatabase {
    public func summary(_ id: UUID) throws -> NoteSummary? { try writer.read { try Self.summary(id, in: $0) } }
    public func summaries() throws -> [UUID: NoteSummary] {
        try writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, body, writtenAt FROM noteSummaries")
            return Dictionary(uniqueKeysWithValues: rows.compactMap(Self.summary).map { ($0.id, $0) })
        }
    }
    /// Agent projections read only the cards being returned, in bounded queries.
    static func summaries(for ids: [UUID], in db: Database) throws -> [UUID: NoteSummary] {
        var result: [UUID: NoteSummary] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, body, writtenAt FROM noteSummaries WHERE id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString))) {
                if let summary = Self.summary(row) { result[summary.id] = summary }
            }
        }
        return result
    }
    /// Ambiguous upcoming candidates need flags/time, never Summary bodies.
    static func summaryWrittenTimes(for ids: [UUID], in db: Database) throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, writtenAt FROM noteSummaries WHERE id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString))) {
                if let id = UUID(uuidString: row["id"]) { result[id] = row["writtenAt"] }
            }
        }
        return result
    }
    func summaryIDs(for ids: [UUID]) throws -> Set<UUID> {
        try writer.read { try Self.summaryIDs(for: ids, in: $0) }
    }
    static func summaryIDs(for ids: [UUID], in db: Database) throws -> Set<UUID> {
        var result = Set<UUID>()
        for start in stride(from: 0, to: ids.count, by: 500) {
            let batch = ids[start..<min(start + 500, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try String.fetchAll(db, sql: "SELECT id FROM noteSummaries WHERE id IN (\(placeholders))", arguments: StatementArguments(batch.map(\.uuidString)))
            result.formUnion(rows.compactMap(UUID.init(uuidString:)))
        }
        return result
    }
    @MainActor @discardableResult public func setSummary(id: UUID, markdown: String, at date: Date? = nil) async throws -> NoteSummary {
        try await setSummary(meeting: id.uuidString, markdown: markdown, timeZone: .current, at: date)
    }
    @MainActor func setSummary(meeting: String, markdown: String, timeZone: TimeZone, at explicitDate: Date? = nil) async throws -> NoteSummary {
        // A title is matched against every card in a read first; the write
        // transaction then re-resolves only that card's id.
        let reference = UUID(uuidString: meeting) != nil ? meeting
            : try await writer.read { try MeetingCardResolver.resolve(meeting, timeZone: timeZone, in: $0).id.uuidString }
        let (summary, syncDirty) = try await writer.write { db -> (NoteSummary, Bool) in
            let card = try MeetingCardResolver.resolve(reference, timeZone: timeZone, in: db)
            let old = try Self.summary(card.id, in: db)
            // Stored precision is milliseconds; even back-to-back calls get a new app timestamp.
            let date = max(explicitDate ?? Date(), (old.flatMap { PlaudTime.parseUTC($0.writtenAt) } ?? .distantPast).addingTimeInterval(0.001))
            let summary = NoteSummary(id: card.id, body: markdown, writtenAt: Self.timestamp(date))
            try Self.store(summary, in: db)
            let dirty = try Self.markOwnSyncMeetingDirty(card.id, at: syncClock(), in: db)
            return (summary, dirty)
        }
        if syncDirty { notifySyncDirty() }
        return summary
    }
    static func summary(_ id: UUID, in db: Database) throws -> NoteSummary? {
        try Row.fetchOne(db, sql: "SELECT id, body, writtenAt FROM noteSummaries WHERE id = ?", arguments: [id.uuidString]).flatMap(summary)
    }
    private static func summary(_ row: Row) -> NoteSummary? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return NoteSummary(id: id, body: row["body"], writtenAt: row["writtenAt"])
    }
    static func store(_ summary: NoteSummary, in db: Database) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO noteSummaries(id, body, writtenAt) VALUES (?, ?, ?)", arguments: [summary.id.uuidString, summary.body, summary.writtenAt])
    }
}

extension CardTextTable {
    static let summaries = CardTextTable(name: "noteSummaries", move: { db, from, to in
        guard let source = try MeetDatabase.summary(from, in: db) else { return }
        var result = NoteSummary(id: to, body: source.body, writtenAt: source.writtenAt)
        if let target = try MeetDatabase.summary(to, in: db) {
            let sourceNewer = (PlaudTime.parseUTC(source.writtenAt) ?? .distantPast) > (PlaudTime.parseUTC(target.writtenAt) ?? .distantPast)
            let newer = sourceNewer ? source : target, older = sourceNewer ? target : source
            result = NoteSummary(id: to, body: newer.body + "\n\n---\n\nEarlier summary (\(older.writtenAt))\n\n" + older.body, writtenAt: newer.writtenAt)
        }
        try MeetDatabase.store(result, in: db)
        try db.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [from.uuidString])
    }, erase: { db, id in
        try db.execute(sql: "DELETE FROM noteSummaries WHERE id = ?", arguments: [id.uuidString])
    }, hasText: { db, id in
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM noteSummaries WHERE id = ? AND trim(body) <> '')", arguments: [id.uuidString]) ?? false
    })
}
