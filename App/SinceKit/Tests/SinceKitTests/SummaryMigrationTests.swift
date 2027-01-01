import XCTest
import GRDB
@testable import SinceKit

// Independent wire/schema expectation; never derive this from the migrator.
let expectedLatestAppMigrationID = "v36-promise-event-order"
let recordingEditAdditions = Set([
    "recordingEditLocks", "recordingEdits", "recordingSummaries", "recordingPieces", "recordingErasures",
    "promiseQuoteSources", "promiseQuoteSources_recording",
    "recordingCutQuotes", "recordingCutQuotes_piece", "recordingCutQuotes_promise", "recordingCutQuotes_recording",
    "syncMeetings", "syncMeetings_queue", "syncMeetings_archive_queue", "syncState", "syncResetTombstones", "syncAudioDeletions", "syncDirtyPeople",
    "syncItems", "syncItems_dirty", "promiseEvents_eventID"
]).union([
    "notes", "noteTitles", "noteSummaries", "noteBodies", "noteProfiles", "noteLinks", "noteMeetings",
    "cardSpaces", "cardSpaceProposals", "documentMeetings", "promises", "promiseEvents", "documents",
    "promiseComments", "promiseLinks"
].flatMap { table in ["INSERT", "UPDATE", "DELETE"].map { "lock_\(table)_\($0)" } })

// Compare every original column and constraint across the additive v23 change.
let legacyNoteColumns = "id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256"
let legacySchemaSQL = "replace(sql, ', callApp TEXT', '') AS sql"

final class SummaryMigrationTests: XCTestCase {
    func testForwardMigrationPreservesV4SchemaRowsAndSearchAndSummaryHasNoForeignKeys() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("summary-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite")
        let id = UUID().uuidString
        let before: [Row] = try {
            let writer = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(writer, upTo: "v4-note-titles")
            return try writer.write { db in
                try db.execute(sql: "INSERT INTO notes(id,plaudID,title,transcript) VALUES (?, 'old-record', 'Title', 'migration transcript')", arguments: [id])
                try db.execute(sql: "INSERT INTO noteTitles VALUES (?, 'Manual')", arguments: [id])
                return try Self.existingState(db)
            }
        }()
        let db = try AppDatabase(url: url)
        try db.writer.write { database in
            XCTAssertEqual(try Self.existingState(database), before)
            XCTAssertEqual(try String.fetchAll(database, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), ["v1-notes", "v2-notes-search", "v3-meetings", "v4-note-titles", "v5-note-summaries", "v6-note-bodies", "v7-note-links", "v8-note-profiles", "v9-note-text-search", "v10-documents", "v11-people", "v12-promises", "v13-lookup-indexes", "v14-companies", "v15-company-logos", "v16-promise-comments", "v17-promise-statuses", "v18-owner-profile", "v19-note-bodies-search", "v20-spaces", "v22-recording-intents", "v23-call-notes", "v24-recording-continuations", "v25-recording-edits", "v26-promise-quote-sources", "v27-continuation-pieces", "v28-sync-meetings", "v29-sync-reset", "v30-fts-secure-delete", "v31-sync-audio", "v32-sync-dirty", "v33-sync-archive", "v34-sync-items", "v35-promise-event-ids", expectedLatestAppMigrationID])
            XCTAssertTrue(try Row.fetchAll(database, sql: "PRAGMA foreign_key_list(noteSummaries)").isEmpty)
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM notes_fts WHERE notes_fts MATCH 'migration'"), 1)
            try database.execute(sql: "INSERT INTO noteSummaries VALUES (?, 'old', 'old-time'); INSERT INTO noteSummaries VALUES (?, 'replacement', 'new-time');", arguments: [id, id])
            XCTAssertEqual(try String.fetchOne(database, sql: "SELECT body FROM noteSummaries"), "replacement")
            XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT count(*) FROM noteSummaries"), 1)
        }
        let fresh = try AppDatabase(url: nil)
        XCTAssertTrue(try fresh.writer.read { try $0.tableExists("noteSummaries") })
    }
    private static func existingState(_ db: Database) throws -> [Row] {
        var rows = try Row.fetchAll(db, sql: "SELECT type,name,\(legacySchemaSQL) FROM sqlite_master WHERE name NOT LIKE '%noteSummaries%' AND name NOT LIKE '%noteBodies%' AND name NOT LIKE '%noteLinks%' AND name NOT LIKE '%noteProfiles%' AND name NOT LIKE 'noteText_%' AND name NOT LIKE 'document%' AND name NOT LIKE 'promise%' AND name NOT IN ('writeCounter', 'noteTitles', 'notes_profile_delete', 'meetings_profile_delete', 'people', 'personPhotos', 'meetingPeople', 'meetingPeople_person', 'ownerEmails', 'meetings_people_delete', 'notes_plaudID', 'deletedPlaudIDs_plaudID', 'noteMeetings_meetingID', 'notes_fts_update', 'companies', 'companyDomains', 'companyDomains_company', 'labels', 'people_company', 'companyLogos', 'ownerProfile', 'spaces', 'spaceResources', 'cardSpaces', 'cardSpaces_space', 'cardSpaceProposals', 'calendarSpaces', 'personSpaces', 'personSpaces_space', 'meetings_spaces_delete', 'databaseMarkers', 'recordingIntents', 'recordingContinuations', 'pendingContinuation') AND name NOT LIKE 'sqlite_%' ORDER BY name")
        rows.removeAll { recordingEditAdditions.contains($0["name"]) }
        rows += try Row.fetchAll(db, sql: "SELECT \(legacyNoteColumns) FROM notes ORDER BY 1")
        for table in ["meetings", "noteMeetings", "deletedPlaudIDs"] { rows += try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1") }
        rows += try Row.fetchAll(db, sql: "SELECT id, title FROM noteTitles ORDER BY id")
        return rows
    }
}
