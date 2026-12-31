import XCTest
import GRDB
@testable import MeetKit

@MainActor final class SearchDatabaseTests: XCTestCase {
    func testInsertedTranscriptIsIndexedAndIntegrityMatchesContent() throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("search", "2026-11-03T08:00:00"), transcript: "Встреча о card fees")
        try database.writer.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM notes_fts WHERE notes_fts MATCH '\"встреч\"*'"), 1)
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES('integrity-check', 1)")
        }
    }
}

extension SearchDatabaseTests {
    private func integrity(_ database: MeetDatabase) throws {
        try database.writer.write { try $0.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES('integrity-check', 1)") }
    }
    func testPrefixANDReservedWordsPunctuationDiacriticsAndHighlights() throws {
        let database = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(database.save(recording: syntheticRecord("one", "2026-11-03T08:00:00", title: "Встреча Card fees"), transcript: "Обсудили встречи и card fees. AND OR NOT NEAR café"))
        let second = try XCTUnwrap(database.save(recording: syntheticRecord("two", "2026-11-03T08:00:00", title: "Встречи Cards"), transcript: "Результат встреч и fees"))
        _ = try database.save(recording: syntheticRecord("three", "2026-11-03T08:00:00", title: "Встреч"), transcript: "Other text")
        XCTAssertEqual(try database.search("встреч").count, 3)
        XCTAssertEqual(Set(try database.search("card fees").map(\.id)), [first.id, second.id])
        for query in ["\"card\" fees", "card* fees", "card:fees", "card-fees", "(card) fees"] {
            XCTAssertEqual(Set(try database.search(query).map(\.id)), [first.id, second.id], query)
        }
        for query in ["AND", "OR", "NOT", "NEAR", "cafe"] { XCTAssertEqual(try database.search(query).map(\.id), [first.id], query) }
        for query in ["", "   \n\t", "\"", "*", "-", ":", "(", "() : * - \""] { XCTAssertTrue(try database.search(query).isEmpty, query) }
        let match = try XCTUnwrap(database.search("card fees").first { $0.id == first.id })
        XCTAssertEqual(match.title.text, "Встреча Card fees")
        XCTAssertEqual(match.title.runs.filter(\.matched).map(\.text), ["Card", "fees"])
        XCTAssertEqual(match.snippet.runs.filter(\.matched).map(\.text), ["card", "fees"])
        XCTAssertTrue(match.snippet.text.contains("Обсудили"))
        try integrity(database)
    }
    func testRawUpsertUpdateDeleteRollbackRebuildAndResetKeepIndexConsistent() async throws {
        let database = try MeetDatabase(url: nil)
        let id = MeetDatabase.noteID(for: "remote").uuidString
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO notes (id, plaudID, title, transcript) VALUES (?, 'remote', 'Before', 'searchable') ON CONFLICT(id) DO UPDATE SET title=excluded.title, transcript=excluded.transcript", arguments: [id])
        }
        XCTAssertEqual(try database.search("search").count, 1); try integrity(database)
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO notes (id, plaudID, title, transcript) VALUES (?, 'remote', 'After', 'changed') ON CONFLICT(id) DO UPDATE SET title=excluded.title, transcript=excluded.transcript", arguments: [id])
        }
        XCTAssertTrue(try database.search("search").isEmpty)
        XCTAssertEqual(try database.search("changed").count, 1); try integrity(database)
        try await database.writer.write { db in
            try db.inSavepoint {
                try db.execute(sql: "UPDATE notes SET transcript='rolledback'")
                return .rollback
            }
        }
        XCTAssertTrue(try database.search("rolledback").isEmpty); try integrity(database)
        try database.rebuildSearchIndex(); try integrity(database)
        XCTAssertEqual(try database.search("changed").count, 1)
        let note = try XCTUnwrap(database.notes().first)
        try await database.delete(note); try integrity(database)
        XCTAssertTrue(try database.search("changed").isEmpty)
        // A separately received stale note stays in notes but is invisible to search.
        try await database.writer.write { try $0.execute(sql: "INSERT INTO notes (id, plaudID, transcript) VALUES (?, 'remote', 'changed')", arguments: [id]) }
        XCTAssertTrue(try database.search("changed").isEmpty)
        let storedNoteCount = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM notes") }
        XCTAssertEqual(storedNoteCount, 1)
        try integrity(database)
        try await database.deleteLocalData(); try integrity(database)
        XCTAssertTrue(try database.search("changed").isEmpty)
        XCTAssertFalse(try database.isDeleted("remote"))
        _ = try database.save(recording: syntheticRecord("remote", "2026-11-03T08:00:00"), transcript: "newaccount")
        XCTAssertEqual(try database.search("newaccount").count, 1); try integrity(database)
    }
    func testMigrationRebuildsExistingV1Rows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("meet.sqlite")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let writer = try DatabaseQueue(path: url.path)
            try MeetDatabase.migrator.migrate(writer, upTo: "v1-notes")
            try writer.write { try $0.execute(sql: "INSERT INTO notes (id, plaudID, title, transcript) VALUES (?, 'legacy', 'Synthetic', 'existing transcript')", arguments: [MeetDatabase.noteID(for: "legacy").uuidString]) }
        }
        let reopened = try MeetDatabase(url: url)
        XCTAssertEqual(try reopened.search("exist").map(\.id), [MeetDatabase.noteID(for: "legacy")])
        try integrity(reopened)
    }
    func testAll300ResultsAreReturnedInRankOrder() throws {
        let database = try MeetDatabase(url: nil)
        for index in 0..<300 {
            _ = try database.save(recording: syntheticRecord("rank-\(index)", "2026-11-03T08:00:00", title: "Common"), transcript: index == 299 ? "needle needle needle" : "needle other other")
        }
        let results = try database.search("needle")
        XCTAssertEqual(results.count, 300)
        XCTAssertEqual(results.first?.id, MeetDatabase.noteID(for: "rank-299"))
        try integrity(database)
    }
}
