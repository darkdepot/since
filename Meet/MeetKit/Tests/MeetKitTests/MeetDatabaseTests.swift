import XCTest
import GRDB
import SQLiteData
@testable import MeetKit

@MainActor final class MeetDatabaseTests: XCTestCase {
    func testGeneratedQueriesFindRawSQLNoteAndTombstoneByUUID() async throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("abc", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(database.save(recording: record, transcript: "UUID round trip"))
        XCTAssertEqual(note.id.uuidString, "FADE5427-6056-5621-89BD-1BE8C33916AD")
        let fetched = try await database.writer.read { try MeetNote.find(#bind(note.id)).fetchOne($0) }
        XCTAssertEqual(fetched, note)
        try await database.delete(note)
        let tombstone = try await database.writer.read { try DeletedPlaudID.find(#bind(note.id)).fetchOne($0) }
        XCTAssertEqual(tombstone?.id, note.id)
        XCTAssertEqual(tombstone?.plaudID, record.id)
        XCTAssertFalse(try XCTUnwrap(tombstone).deletedAt.isEmpty)
    }
    func testUUIDv5UsesFullPlaudIdentityAndKnownNamespace() {
        XCTAssertEqual(MeetDatabase.plaudNamespace.uuidString.lowercased(), "8c9276b7-72cb-5c03-9b2c-cc88dc1762a9")
        for (id, expected) in [("synthetic-recording-1", "29d7cff8-4fcf-5aec-b64c-8a327dd84fd9"), ("of_0123456789abcdef0123456789abcdef", "9761a632-3a74-5738-96d8-242e3d93022f"), ("abc", "fade5427-6056-5621-89bd-1be8c33916ad")] {
            XCTAssertEqual(MeetDatabase.noteID(for: id).uuidString.lowercased(), expected)
        }
    }
    func testSaveIsIdempotentAndEmptyAnswerPreservesReadableTextAndHash() throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("abc", "2026-11-03T08:00:00")
        let first = try XCTUnwrap(database.save(recording: record, transcript: "Keep searchable text"))
        let before = try database.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
        XCTAssertEqual(try database.save(recording: record, transcript: "Keep searchable text"), first)
        XCTAssertEqual(try database.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }, before)
        let pending = try XCTUnwrap(database.save(recording: record, transcript: ""))
        XCTAssertEqual(pending.transcriptStatus, .processing)
        XCTAssertEqual(pending.transcriptSHA256, first.transcriptSHA256)
        XCTAssertEqual(try database.transcript(for: pending), .ready("Keep searchable text"))
        XCTAssertTrue(pending.transcript.contains("searchable")) // FTS indexing is covered by SearchDatabaseTests.
        let empty = try XCTUnwrap(database.save(recording: syntheticRecord("empty", "2026-11-03T09:00:00"), transcript: nil))
        XCTAssertEqual(empty.transcriptStatus, .processing)
        XCTAssertEqual(try database.transcript(for: empty), .processing)
    }
}

extension MeetDatabaseTests {
    func testSchemaDefaultsAndNullReplacementMatchSyncContract() throws {
        let database = try MeetDatabase(url: nil)
        try database.writer.write { db in
            let notes = try Row.fetchAll(db, sql: "PRAGMA table_info(notes)")
            XCTAssertEqual(notes.map { $0["name"] as String }, ["id", "plaudID", "title", "start", "durationSeconds", "transcriptStatus", "transcript", "transcriptSHA256", "callApp"])
            XCTAssertEqual(notes.map { $0["type"] as String }, ["TEXT", "TEXT", "TEXT", "TEXT", "INTEGER", "TEXT", "TEXT", "TEXT", "TEXT"])
            XCTAssertEqual(notes.map { $0["notnull"] as Int }, [1, 1, 1, 1, 1, 1, 1, 1, 0])
            let tombstones = try Row.fetchAll(db, sql: "PRAGMA table_info(deletedPlaudIDs)")
            XCTAssertEqual(tombstones.map { $0["name"] as String }, ["id", "plaudID", "deletedAt"])
            XCTAssertTrue(tombstones.allSatisfy { $0["type"] as String == "TEXT" && $0["notnull"] as Int == 1 })
            for (id, suffix) in [("defaults", ""), ("nulls", ", plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256")] {
                let nulls = suffix.isEmpty ? "" : ", NULL, NULL, NULL, NULL, NULL, NULL, NULL"
                try db.execute(sql: "INSERT INTO notes (id\(suffix)) VALUES (?\(nulls))", arguments: [id])
                let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM notes WHERE id = ?", arguments: [id]))
                for column in ["plaudID", "title", "transcript", "transcriptSHA256"] { XCTAssertEqual(row[column] as String, "") }
                XCTAssertEqual(row["durationSeconds"] as Int, 0)
                XCTAssertEqual(row["start"] as String, "1970-01-01T00:00:00Z")
                XCTAssertEqual(row["transcriptStatus"] as String, "processing")
            }
            try db.execute(sql: "INSERT INTO deletedPlaudIDs (id) VALUES ('defaults'); INSERT INTO deletedPlaudIDs (id, plaudID, deletedAt) VALUES ('nulls', NULL, NULL)")
            for row in try Row.fetchAll(db, sql: "SELECT * FROM deletedPlaudIDs") {
                XCTAssertEqual(row["plaudID"] as String, "")
                XCTAssertEqual(row["deletedAt"] as String, "1970-01-01T00:00:00Z")
            }
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(notes)").isEmpty)
            // Only the primary key is unique (sync contract); v13 adds a plain lookup index on plaudID.
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA index_list(notes)").filter { $0["unique"] as Bool }.count, 1)
        }
    }
    func testTitleChangeDoesNotWriteUnchangedTranscriptColumns() throws {
        let database = try MeetDatabase(url: nil)
        _ = try database.save(recording: syntheticRecord("abc", "2026-11-03T08:00:00"), transcript: "Same text")
        try database.writer.write { db in
            try db.execute(sql: "CREATE TABLE writes (columnName TEXT); CREATE TRIGGER log_transcript AFTER UPDATE OF transcript ON notes BEGIN INSERT INTO writes VALUES ('transcript'); END; CREATE TRIGGER log_hash AFTER UPDATE OF transcriptSHA256 ON notes BEGIN INSERT INTO writes VALUES ('hash'); END")
        }
        let changed = try XCTUnwrap(database.save(recording: syntheticRecord("abc", "2026-11-03T08:00:00", title: "Changed"), transcript: "Same text"))
        XCTAssertEqual(changed.title, "Changed")
        XCTAssertEqual(try database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM writes") }, 0)
    }
    func testDeleteRollsBackTombstoneOnFailureThenBlocksEveryReimport() async throws {
        let database = try MeetDatabase(url: nil)
        let record = try syntheticRecord("abc", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(database.save(recording: record, transcript: "Keep until committed"))
        try await database.writer.write { try $0.execute(sql: "CREATE TRIGGER fail_delete BEFORE DELETE ON notes BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END") }
        do { try await database.delete(note); XCTFail("Expected operation to reject") } catch {}
        XCTAssertFalse(try database.isDeleted(record.id))
        XCTAssertEqual(try database.notes(), [note])
        try await database.writer.write { try $0.execute(sql: "DROP TRIGGER fail_delete") }
        try await database.delete(note)
        XCTAssertTrue(try database.isDeleted(record.id))
        XCTAssertTrue(try database.notes().isEmpty)
        XCTAssertNil(try database.save(recording: record, transcript: "Should not return"))
        // A remote/offline insert arriving after a tombstone is invisible before T4 cleanup.
        try await database.writer.write { try $0.execute(sql: "INSERT INTO notes (id, plaudID, transcript) VALUES (?, ?, 'stale')", arguments: [note.id.uuidString, record.id]) }
        XCTAssertTrue(try database.notes().isEmpty)
        XCTAssertEqual(try database.transcript(for: note), .processing)
    }
    func testFileDatabaseUsesWALAndPersistsRowsAcrossReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("meet.sqlite")
        do {
            let database = try MeetDatabase(url: url)
            XCTAssertTrue(database.wasCreated)
            XCTAssertEqual(try database.writer.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "wal")
            _ = try database.save(recording: syntheticRecord("persist", "2026-11-03T08:00:00"), transcript: "Saved")
        }
        let reopened = try MeetDatabase(url: url)
        XCTAssertFalse(reopened.wasCreated)
        XCTAssertEqual(try reopened.notes().map(\.plaudID), ["persist"])
        XCTAssertEqual(try reopened.notes().first?.transcript, "Saved")
        XCTAssertEqual(MeetApplication.dataDirectory(forBundleIdentifier: "io.darkdepot.meet").appendingPathComponent("meet.sqlite").path,
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Meet/meet.sqlite").path)
        XCTAssertEqual(MeetDatabase.defaultURL.path, FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Meet Dev/meet.sqlite").path)
    }
}
