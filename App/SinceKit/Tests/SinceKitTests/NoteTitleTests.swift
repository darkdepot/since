import XCTest
import GRDB
import SQLiteData
@testable import SinceKit

@MainActor final class NoteTitleTests: XCTestCase {
    func testSaveResultKeepsDisplayTitleWhileUpdatingPlaudMetadata() async throws {
        let db = try AppDatabase(url: nil)
        let first = try syntheticRecord("uniform-title", "2026-11-03T08:00:00", title: "Plaud original")
        let note = try XCTUnwrap(db.save(recording: first, transcript: "Text"))
        try db.rename(note.id, to: "Manual display")
        XCTAssertEqual(try db.note(note.id)?.title, "Manual display")
        let updated = try syntheticRecord(first.id, "2026-11-03T08:00:00", title: "Plaud updated")
        let saved = try XCTUnwrap(db.save(recording: updated, transcript: "Text"))
        XCTAssertEqual(saved.title, "Manual display")
        XCTAssertEqual(try db.notes().first?.title, saved.title)
        XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Plaud updated")
        XCTAssertEqual(try db.note(note.id)?.title, saved.title)
        try db.rename(note.id, to: "")
        XCTAssertEqual(try db.note(note.id)?.title, "Plaud updated")
        try await db.delete(saved)
        XCTAssertNil(try db.note(note.id))
    }

    func testFreshSchemaHasIndependentStrictTitleTableAndSearchView() throws {
        let database = try AppDatabase(url: nil)
        try database.writer.read { db in
            XCTAssertTrue(try db.tableExists("noteTitles"))
            XCTAssertTrue(try db.viewExists("noteSearch"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT strict FROM pragma_table_list WHERE name = 'noteTitles'"), 1)
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(noteTitles)")
            XCTAssertEqual(columns.map { $0["name"] as String }, ["id", "title", "seq"])
            XCTAssertEqual(columns.map { $0["type"] as String }, ["TEXT", "TEXT", "INTEGER"])
            XCTAssertTrue(columns.allSatisfy { $0["notnull"] as Int == 1 })
        }
        let id = UUID()
        try database.rename(id, to: "Generated lookup")
        let row = try database.writer.read { try NoteTitle.find(#bind(id)).fetchOne($0) }
        XCTAssertEqual(row?.id, id); XCTAssertEqual(row?.title, "Generated lookup")
    }
}

extension NoteTitleTests {
    private func title(_ db: AppDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT title FROM noteTitles WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func integrity(_ db: AppDatabase) throws {
        try db.writer.write { try $0.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)") }
    }
    func testTrimResetAndNoOpWritesKeepIndependentRowAndPlaudTitle() throws {
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("rename", "2026-11-03T08:00:00", title: "Original"), transcript: "Transcript"))
        let before = try db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
        try db.rename(note.id, to: " \n\t ")
        XCTAssertNil(try title(db, note.id))
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }, before)
        try db.rename(note.id, to: "  Manual title\n")
        XCTAssertEqual(try title(db, note.id), "Manual title")
        XCTAssertEqual(try db.notes().first?.title, "Manual title")
        let renamed = try XCTUnwrap(db.noteSummaries().first)
        XCTAssertEqual(renamed.title, "Manual title"); XCTAssertEqual(renamed.plaudTitle, "Original"); XCTAssertEqual(renamed.manualTitle, "Manual title")
        let changes = try db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
        try db.rename(note.id, to: "\tManual title ")
        XCTAssertEqual(try db.writer.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }, changes)
        try db.rename(note.id, to: "\n ")
        XCTAssertEqual(try title(db, note.id), "")
        XCTAssertEqual(try db.noteSummaries().first?.title, "Original"); XCTAssertNil(try db.noteSummaries().first?.manualTitle)
        _ = try db.save(recording: syntheticRecord("rename", "2026-11-03T08:00:00", title: "Updated Plaud"), transcript: "Updated transcript")
        XCTAssertEqual(try title(db, note.id), "")
        XCTAssertEqual(try db.notes().first?.title, "Updated Plaud")
        try integrity(db)
    }
    func testSaveAndPeriodAndFullImportsNeverWriteManualTitlesButUpdatePlaud() async throws {
        let db = try AppDatabase(url: nil)
        let now = try XCTUnwrap(PlaudTime.parseUTC("2026-11-04T00:00:00"))
        let source = ImportSource([[]])
        let importer = PlaudImporter(source: source, database: db)
        let policy = SyncPolicy(firstLaunch: now.addingTimeInterval(-30 * 86_400), lastSync: now, lastFullScan: now)
        let old = try syntheticRecord("import-title", "2026-11-03T08:00:00", title: "Original")
        let note = try XCTUnwrap(db.save(recording: old, transcript: nil))
        try db.rename(note.id, to: "Personal")
        try await db.writer.write { try $0.execute(sql: "CREATE TABLE titleWrites(value TEXT); CREATE TRIGGER log_title_update AFTER UPDATE ON noteTitles BEGIN INSERT INTO titleWrites VALUES (new.title); END; CREATE TRIGGER log_title_insert AFTER INSERT ON noteTitles BEGIN INSERT INTO titleWrites VALUES (new.title); END; CREATE TRIGGER log_title_delete AFTER DELETE ON noteTitles BEGIN INSERT INTO titleWrites VALUES (old.title); END") }
        let updated = try syntheticRecord(old.id, "2026-11-03T08:00:00", title: "Renamed in Plaud")
        _ = try db.save(recording: updated, transcript: nil)
        XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Renamed in Plaud")
        // Outside the list, a processing retry must reconstruct its metadata from Plaud, not the manual name.
        _ = try await importer.sync(policy: policy, now: now)
        XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Renamed in Plaud")
        let period = try syntheticRecord(old.id, "2026-11-03T08:00:00", title: "Period title")
        await source.replacePages([[period]]); await source.setTranscript(old.id, [syntheticTranscript()])
        for _ in 0..<2 { try await importer.importPeriod(from: old.start, through: old.start, timeZone: .gmt) }
        XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Period title")
        let full = try syntheticRecord(old.id, "2026-11-03T08:00:00", title: "Full sweep title")
        await source.replacePages([[full]])
        _ = try await importer.sync(policy: policy, now: now, manual: true)
        XCTAssertEqual(try db.noteSummaries().first?.plaudTitle, "Full sweep title")
        XCTAssertEqual(try db.noteSummaries().first?.title, "Personal")
        XCTAssertEqual(try title(db, note.id), "Personal")
        let writes = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM titleWrites") }
        XCTAssertEqual(writes, 0)
        try db.rename(note.id, to: " ")
        await source.replacePages([[period]])
        try await importer.importPeriod(from: old.start, through: old.start, timeZone: .gmt)
        XCTAssertEqual(try title(db, note.id), "")
        XCTAssertEqual(try db.noteSummaries().first?.title, "Period title")
        try integrity(db)
    }
    func testSearchReplacesOldTitleHighlightsManualAndTracksEveryTriggerTransition() async throws {
        let db = try AppDatabase(url: nil)
        let record = try syntheticRecord("fts-title", "2026-11-03T08:00:00", title: "Orchid")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "BodyOnly"))
        try integrity(db)
        for manual in ["Cedar", "Birch", "", "Maple"] {
            try db.rename(note.id, to: manual)
            XCTAssertEqual(try db.search("Orchid").count, manual.isEmpty ? 1 : 0)
            XCTAssertEqual(try db.search("BodyOnly").count, 1)
            if !manual.isEmpty {
                let match = try XCTUnwrap(db.search(manual).first)
                XCTAssertEqual(match.title.text, manual)
                XCTAssertEqual(match.title.runs.filter(\.matched).map(\.text), [manual])
            }
            try integrity(db)
        }
        _ = try db.save(recording: syntheticRecord(record.id, "2026-11-03T08:00:00", title: "Willow"), transcript: "NewBody")
        XCTAssertEqual(try db.search("Maple").count, 1); XCTAssertTrue(try db.search("Willow").isEmpty)
        try integrity(db)
        try await db.writer.write { try $0.execute(sql: "DELETE FROM noteTitles WHERE id = ?", arguments: [note.id.uuidString]) }
        XCTAssertTrue(try db.search("Maple").isEmpty); XCTAssertEqual(try db.search("Willow").count, 1)
        try integrity(db)
        try db.rename(note.id, to: "Elm")
        try db.rebuildSearchIndex(); try integrity(db)
        XCTAssertEqual(try db.search("Elm").count, 1)
        try await db.delete(note); try integrity(db)
        XCTAssertNil(try title(db, note.id)); XCTAssertTrue(try db.search("Elm").isEmpty)
    }
    func testOrphanTitleWaitsForNoteThenDeletionAndResetCleanItAtomically() async throws {
        let db = try AppDatabase(url: nil)
        let id = AppDatabase.noteID(for: "orphan")
        try db.rename(id, to: "ArrivedFirst")
        XCTAssertTrue(try db.notes().isEmpty); XCTAssertTrue(try db.noteSummaries().isEmpty); XCTAssertTrue(try db.search("ArrivedFirst").isEmpty)
        try integrity(db)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("orphan", "2026-11-03T08:00:00", title: "Plaud"), transcript: "Text"))
        XCTAssertEqual(try db.search("ArrivedFirst").map(\.id), [id]); try integrity(db)
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER fail_title_delete BEFORE DELETE ON notes BEGIN SELECT RAISE(ABORT, 'rollback'); END") }
        do { try await db.delete(note); XCTFail("Expected operation to reject") } catch {}
        XCTAssertEqual(try title(db, id), "ArrivedFirst"); XCTAssertFalse(try db.isDeleted(note.plaudID)); try integrity(db)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_title_delete") }
        try await db.delete(note); XCTAssertNil(try title(db, id)); try integrity(db)
        try db.rename(UUID(), to: "Another orphan")
        try await db.deleteLocalData()
        let titleCountAfterReset = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteTitles") }
        XCTAssertEqual(titleCountAfterReset, 0)
        try integrity(db)
    }
    func testMigrationFromEveryReleasedSchemaPreservesPayloadAndRebuildsSearch() throws {
        for version in ["v1-notes", "v2-notes-search", "v3-meetings"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
            defer { try? FileManager.default.removeItem(at: url) }
            let id = AppDatabase.noteID(for: version)
            var original: Row!
            do {
                let writer = try DatabaseQueue(path: url.path)
                try AppDatabase.migrator.migrate(writer, upTo: version)
                try writer.write { db in
                    try db.execute(sql: "INSERT INTO notes (id, plaudID, title, transcript) VALUES (?, ?, 'Legacy orchid', 'Body')", arguments: [id.uuidString, version])
                    original = try Row.fetchOne(db, sql: "SELECT \(legacyNoteColumns) FROM notes")
                    if version == "v3-meetings" {
                        try db.execute(sql: "INSERT INTO meetings (id, title) VALUES ('meeting', 'Untouched'); INSERT INTO noteMeetings (noteID, meetingID, link) VALUES (?, 'meeting', 'manual')", arguments: [id.uuidString])
                    }
                }
            }
            let db = try AppDatabase(url: url)
            try db.writer.read { db in
                XCTAssertEqual(try Row.fetchOne(db, sql: "SELECT \(legacyNoteColumns) FROM notes"), original)
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations"), ["v1-notes", "v2-notes-search", "v3-meetings", "v4-note-titles", "v5-note-summaries", "v6-note-bodies", "v7-note-links", "v8-note-profiles", "v9-note-text-search", "v10-documents", "v11-people", "v12-promises", "v13-lookup-indexes", "v14-companies", "v15-company-logos", "v16-promise-comments", "v17-promise-statuses", "v18-owner-profile", "v19-note-bodies-search", "v20-spaces", "v22-recording-intents", "v23-call-notes", "v24-recording-continuations", "v25-recording-edits", "v26-promise-quote-sources", "v27-continuation-pieces", "v28-sync-meetings", "v29-sync-reset", "v30-fts-secure-delete", "v31-sync-audio", "v32-sync-dirty", "v33-sync-archive", "v34-sync-items", "v35-promise-event-ids", expectedLatestAppMigrationID])
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT strict FROM pragma_table_list WHERE name = 'noteTitles'"), 1)
                XCTAssertTrue(try db.viewExists("noteSearch"))
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteTitles"), 0)
                if version == "v3-meetings" {
                    XCTAssertEqual(try String.fetchOne(db, sql: "SELECT title FROM meetings"), "Untouched")
                    XCTAssertEqual(try String.fetchOne(db, sql: "SELECT meetingID FROM noteMeetings"), "meeting")
                }
            }
            XCTAssertEqual(try db.search("orchid").map(\.id), [id]); try integrity(db)
        }
    }
    func testManualTitleSurvivesReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let id = AppDatabase.noteID(for: "persistent-title")
        do {
            let db = try AppDatabase(url: url)
            _ = try db.save(recording: syntheticRecord("persistent-title", "2026-11-03T08:00:00"), transcript: "Text")
            try db.rename(id, to: "Persistent")
        }
        let reopened = try AppDatabase(url: url)
        XCTAssertEqual(try reopened.notes().first?.title, "Persistent")
        XCTAssertEqual(try title(reopened, id), "Persistent")
        XCTAssertEqual(try reopened.search("Persistent").map(\.id), [id]); try integrity(reopened)
    }
    @MainActor func testSearchObservationRefreshesInitiallyEmptyMatchOnRenameAndReset() async throws {
        let db = try AppDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("observe-title", "2026-11-03T08:00:00"), transcript: "Body"))
        let empty = expectation(description: "Initial empty search")
        let renamed = expectation(description: "Rename enters results")
        let reset = expectation(description: "Reset leaves results")
        var step = 0
        let observation = db.observeSearch("Personal", onError: { XCTFail("\($0)") }, onChange: { results in
            if step == 0 && results.isEmpty { empty.fulfill(); step = 1 }
            else if step == 1 && results.map(\.id) == [note.id] { renamed.fulfill(); step = 2 }
            else if step == 2 && results.isEmpty { reset.fulfill(); step = 3 }
        })
        defer { observation.cancel() }
        await fulfillment(of: [empty], timeout: 3)
        try db.rename(note.id, to: "Personal")
        await fulfillment(of: [renamed], timeout: 3)
        try db.rename(note.id, to: " ")
        await fulfillment(of: [reset], timeout: 3)
    }
}
