import XCTest
import GRDB
import AppKit
import Combine
@testable import MeetKit

@MainActor final class NoteTextSearch275Tests: XCTestCase {
    func testFindsNotesAndDescriptionWhileBothMCPPathsStayUnchanged() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("text-search", "2026-11-03T08:00:00", title: "Card review"), transcript: "legacy transcript"))
        try db.notesModel.setBody("# Заголовок заметки\n**текст**", for: note.id)
        try db.updateCard(note.id, description: "Rivet")
        let before = try db.search("legacy")
        let pageBefore = try db.search("legacy", from: nil, to: nil, after: nil, limit: 100).results
        let notes = await appResults(db, "Заголовок заметки")
        XCTAssertEqual(notes.map(\.id), [note.id])
        XCTAssertEqual(notes.first?.snippet.text, "Заголовок заметки текст")
        XCTAssertEqual(notes.first?.snippet.runs.filter(\.matched).map(\.text), ["Заголовок", "заметки"])
        let description = await appResults(db, "riv")
        XCTAssertEqual(description.map(\.id), [note.id])
        XCTAssertEqual(description.first?.snippet.runs.filter(\.matched).map(\.text), ["Rivet"])
        XCTAssertEqual(try db.search("legacy"), before)
        XCTAssertEqual(try db.search("legacy", from: nil, to: nil, after: nil, limit: 100).results, pageBefore)
        XCTAssertTrue(try db.search("Заголовок").isEmpty)
        XCTAssertTrue(try db.search("Rivet", from: nil, to: nil, after: nil, limit: 100).results.isEmpty)
    }

    func testEveryWordCanComeFromEitherIndexAndLegacyMatchesKeepRankBeforeChronologicalExtras() async throws {
        let db = try MeetDatabase(url: nil)
        let legacy = try XCTUnwrap(db.save(recording: syntheticRecord("legacy", "2026-11-01T08:00:00", title: "Café card"), transcript: "fees fees"))
        let older = try XCTUnwrap(db.save(recording: syntheticRecord("older", "2026-11-02T08:00:00", title: "Café card"), transcript: "unrelated"))
        let newer = try XCTUnwrap(db.save(recording: syntheticRecord("newer", "2026-11-03T08:00:00", title: "Café card"), transcript: "unrelated"))
        try db.notesModel.setBody("fees", for: legacy.id)
        try db.notesModel.setBody("**fees** Приветствие", for: older.id)
        try db.updateCard(newer.id, description: "fees")
        let expectedLegacy = try db.search("card fee")
        let results = await appResults(db, "card fee")
        XCTAssertEqual(results.map(\.id), expectedLegacy.map(\.id) + [newer.id, older.id])
        XCTAssertEqual(results.first?.snippet, expectedLegacy.first?.snippet.displayPlainText)
        XCTAssertEqual(results.first?.title, expectedLegacy.first?.title)
        XCTAssertEqual(results.last?.title.runs.filter(\.matched).map(\.text), ["card"])
        XCTAssertEqual(results.last?.snippet.runs.filter(\.matched).map(\.text), ["fees"])
        XCTAssertEqual(results.first?.id, legacy.id)
        let missing = await appResults(db, "card fee absent")
        XCTAssertTrue(missing.isEmpty)
        let cyrillic = await appResults(db, "cafe привет")
        XCTAssertEqual(cyrillic.map(\.id), [older.id])
        let splitText = await appResults(db, "привет riv")
        XCTAssertTrue(splitText.isEmpty)
        try db.updateCard(older.id, description: "Rivet")
        let bothTextColumns = await appResults(db, "привет riv")
        XCTAssertEqual(bothTextColumns.map(\.id), [older.id])
        for query in ["", "   ", "() : * - \""] {
            let empty = await appResults(db, query)
            XCTAssertTrue(empty.isEmpty)
        }
        try db.notesModel.setBody("AND OR NOT NEAR", for: older.id)
        for query in ["AND", "OR", "NOT", "NEAR"] {
            let reserved = await appResults(db, query)
            XCTAssertEqual(reserved.map(\.id), [older.id])
        }
    }

    func testAutosaveUpsertDescriptionClearsAndDeletesRefreshBothColumnsAtomically() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("autosave-index", "2026-11-03T08:00:00"), transcript: "unchanged transcript"))
        let model = NotesModel(database: db, now: { Date() }, schedule: { _, _ in {} })
        db.notesModel = model
        let editor = NSTextView(frame: .zero)
        try model.mountTestEditor(editor, to: note.id)
        defer { try? model.closeEditor() }
        for text in ["initialword", "replacementword"] {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            let saved = expectation(description: "autosave upsert completion") { !model.isDirty }
            model.autosave()
            await fulfillment(of: [saved], timeout: 3)
            XCTAssertNil(model.error)
            let result = await appResults(db, text)
            XCTAssertEqual(result.map(\.id), [note.id])
        }
        try model.closeEditor()
        let old = await appResults(db, "initialword")
        XCTAssertTrue(old.isEmpty)
        try db.updateCard(note.id, description: "Rivet")
        try db.updateCard(note.id, description: "")
        var cleared = await appResults(db, "Rivet")
        XCTAssertTrue(cleared.isEmpty)
        try db.updateCard(note.id, description: "Rivet")
        try await db.writer.write { try $0.execute(sql: "UPDATE noteProfiles SET description=NULL WHERE id=?", arguments: [note.id.uuidString]) }
        cleared = await appResults(db, "Rivet")
        XCTAssertTrue(cleared.isEmpty)
        try db.updateCard(note.id, description: "retainedword")
        try await db.writer.write { try $0.execute(sql: "DELETE FROM noteBodies WHERE id=?", arguments: [note.id.uuidString]) }
        let retained = await appResults(db, "retained")
        XCTAssertEqual(retained.map(\.id), [note.id])
        let erasedBody = await appResults(db, "replacementword")
        XCTAssertTrue(erasedBody.isEmpty)
        try db.notesModel.setBody("retainedbody", for: note.id)
        try await db.writer.write { try $0.execute(sql: "DELETE FROM noteProfiles WHERE id=?", arguments: [note.id.uuidString]) }
        let erasedDescription = await appResults(db, "retainedword")
        XCTAssertTrue(erasedDescription.isEmpty)
        let retainedBody = await appResults(db, "retainedbody")
        XCTAssertEqual(retainedBody.map(\.id), [note.id])
        try await db.writer.write { database in
            try database.inSavepoint {
                try database.execute(sql: "UPDATE noteBodies SET body='rollbackword'; INSERT INTO noteProfiles(id,tileColor,description) VALUES (?, 'blue', 'rollbackdescription')", arguments: [note.id.uuidString])
                return .rollback
            }
        }
        let rolledBack = await appResults(db, "rollback")
        XCTAssertTrue(rolledBack.isEmpty)
        let afterRollback = await appResults(db, "retainedbody")
        XCTAssertEqual(afterRollback.map(\.id), [note.id])
    }

    func testIndexWaitsForNoteAndCalendarBodyDescriptionMoveOnLink() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("Calendar-only", Date(timeIntervalSince1970: 1_793_686_400))
        try db.updateCard(event.meetingID, description: "Rivet", materializing: MeetMeeting(event: event))
        try db.notesModel.setBody("Заголовок заметки", for: event.meetingID)
        let absent = await appResults(db, "Rivet")
        XCTAssertTrue(absent.isEmpty)
        let countBefore = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteText_fts") }
        XCTAssertEqual(countBefore, 0)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("linked-text", "2026-11-03T08:00:00"), transcript: "recording"))
        try await db.link(noteID: note.id, to: event)
        for query in ["Заголовок замет", "Rivet", "Заголовок Rivet"] {
            let result = await appResults(db, query)
            XCTAssertEqual(result.map(\.id), [note.id])
        }
        // Another body arrives before its recording (import/sync ordering).
        let laterID = MeetDatabase.noteID(for: "later-note")
        try db.notesModel.setBody("earlierbody", for: laterID)
        _ = try db.save(recording: syntheticRecord("later-note", "2026-11-04T08:00:00"), transcript: nil)
        let later = await appResults(db, "earlierbody")
        XCTAssertEqual(later.map(\.id), [laterID])
    }

    func testDeletedNoteHasNoOrphanIndexRowAndSummaryTombstoneAndEmptyPlaudStayExcluded() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("deleted-text", "2026-11-03T08:00:00"), transcript: "recording"))
        try db.notesModel.setBody("indexedword", for: note.id)
        try db.updateCard(note.id, description: "indexeddescription")
        _ = try await db.setSummary(id: note.id, markdown: "summaryonlyword")
        let summary = await appResults(db, "summaryonlyword")
        XCTAssertTrue(summary.isEmpty)
        XCTAssertTrue(try db.search("summaryonlyword").isEmpty)
        let storedRowid = try await db.writer.read { try Int64.fetchOne($0, sql: "SELECT rowid FROM notes WHERE id=?", arguments: [note.id.uuidString]) }
        let rowid = try XCTUnwrap(storedRowid)
        try await db.delete(note)
        let deleted = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteText_fts WHERE rowid=?", arguments: [rowid]) }
        XCTAssertEqual(deleted, 0, "Direct index read must catch orphans even without the notes JOIN")
        try await db.writer.write { database in
            try database.execute(sql: "INSERT INTO notes(id,plaudID) VALUES (?, 'deleted-text'); INSERT INTO notes(id,plaudID) VALUES (?, '')", arguments: [note.id.uuidString, UUID().uuidString])
            try database.execute(sql: "INSERT INTO noteBodies SELECT id,'indexedword','time' FROM notes WHERE plaudID='' ")
        }
        let excluded = await appResults(db, "indexedword")
        XCTAssertTrue(excluded.isEmpty)
        try await db.deleteLocalData()
        let resetCount = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteText_fts") }
        XCTAssertEqual(resetCount, 0)
    }

    func testRawNotesDeleteLeavesNoIndexRowInEitherProfileCascadeTriggerOrder() async throws {
        for recreateCascade in [false, true] {
            let db = try MeetDatabase(url: nil)
            let note = try XCTUnwrap(db.save(recording: syntheticRecord("raw-delete", "2026-11-03T08:00:00"), transcript: "recording"))
            try db.notesModel.setBody("bodyword", for: note.id)
            try db.updateCard(note.id, description: "descriptionword")
            try await db.writer.write { database in
                let rowid = try XCTUnwrap(Int64.fetchOne(database, sql: "SELECT rowid FROM notes WHERE id=?", arguments: [note.id.uuidString]))
                if recreateCascade {
                    let cascade = try XCTUnwrap(String.fetchOne(database, sql: "SELECT sql FROM sqlite_master WHERE name='notes_profile_delete'"))
                    try database.execute(sql: "DROP TRIGGER notes_profile_delete")
                    try database.execute(sql: cascade)
                }
                try database.execute(sql: "DELETE FROM notes WHERE id=?", arguments: [note.id.uuidString])
                XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM noteText_fts WHERE rowid=?", arguments: [rowid]), 0)
                XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM noteProfiles WHERE id=?", arguments: [note.id.uuidString]), 0)
                try database.execute(sql: "INSERT INTO noteText_fts(noteText_fts) VALUES ('integrity-check')")
            }
        }
    }

    func testOpenSearchUpdatesOnBodyAndDescriptionChangesWithoutEditingQuery() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try XCTUnwrap(db.save(recording: syntheticRecord("live-text", "2026-11-03T08:00:00"), transcript: "recording"))
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        model.openSearch(); model.searchQuery = "needle"
        await wait(model) { $0.isEmpty }
        try db.notesModel.setBody("needle", for: note.id)
        await wait(model) { $0.map(\.id) == [note.id] }
        try db.notesModel.setBody("", for: note.id)
        await wait(model) { $0.isEmpty }
        try db.updateCard(note.id, description: "needle")
        await wait(model) { $0.map(\.id) == [note.id] }
        try db.updateCard(note.id, description: "")
        await wait(model) { $0.isEmpty }
        model.closeSearch()
    }

    private func wait(_ model: MeetModel, _ predicate: @escaping ([NoteSearchResult]) -> Bool) async {
        let delivered = expectation(description: "live text search") { predicate(model.searchResults) }
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertTrue(predicate(model.searchResults))
    }

    private func appResults(_ db: MeetDatabase, _ query: String) async -> [NoteSearchResult] {
        let delivered = expectation(description: "app search: \(query)")
        var results: [NoteSearchResult] = []
        let observation = db.observeSearch(query, onError: { XCTFail("\($0)"); delivered.fulfill() },
            onChange: { results = $0; delivered.fulfill() })
        await fulfillment(of: [delivered], timeout: 3)
        observation.cancel()
        return results
    }
}
