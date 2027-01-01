import XCTest
import GRDB
@testable import SinceKit

final class NoteTextMigration275Tests: XCTestCase {
    // Explicit additive allowance; every pre-existing schema object and row must survive verbatim.
    private let additions = recordingEditAdditions.union([
        "noteText_fts", "noteText_fts_data", "noteText_fts_idx", "noteText_fts_content", "noteText_fts_docsize", "noteText_fts_config",
        "noteText_notes_insert", "noteText_notes_delete",
        "noteText_noteBodies_insert", "noteText_noteBodies_update", "noteText_noteBodies_delete",
        "noteText_noteProfiles_insert", "noteText_noteProfiles_update", "noteText_noteProfiles_delete",
        // v10-documents: empty new tables only; no existing object or row changes.
        "documents", "documentMeetings", "documentVersions", "documentMeetings_card_position", "documentVersions_superseded",
        // v11-people: empty new tables and a meetings trigger that only touches meetingPeople.
        "people", "personPhotos", "meetingPeople", "meetingPeople_person", "ownerEmails", "meetings_people_delete",
        // v12-promises: empty new tables, their indexes and a promises-only delete trigger.
        "promises", "promises_card", "promises_person", "promiseLinks",
        "promiseEvents", "promiseEvents_promise", "promiseEvents_card", "promises_delete",
        // v13-lookup-indexes: plain indexes; notes_fts_update now fires only for title/transcript.
        "notes_plaudID", "deletedPlaudIDs_plaudID", "noteMeetings_meetingID", "notes_fts_update",
        // v14-companies: empty new tables and indexes (people gains link columns).
        "companies", "companyDomains", "companyDomains_company", "labels", "people_company",
        // v15-company-logos: an empty table of company images.
        "companyLogos",
        // v16-promise-comments: an empty table, its indexes and delete triggers on promises and comments.
        "promiseComments", "promiseComments_promise", "promiseComments_parent", "promises_comments_delete", "promiseComments_replies_delete",
        // v17-promise-statuses: the seeded statuses table.
        "promiseStatuses",
        // v18-owner-profile: an empty one-row table of the owner's profile.
        "ownerProfile",
        // v19-note-bodies-search: an external-content index over noteBodies and its index-only triggers.
        "noteBodies_fts", "noteBodies_fts_data", "noteBodies_fts_idx", "noteBodies_fts_docsize", "noteBodies_fts_config",
        "noteBodies_fts_insert", "noteBodies_fts_update", "noteBodies_fts_delete",
        // v20-spaces: new tables (Personal seeded), their indexes and a meetings trigger that only touches space rows.
        "spaces", "spaceResources", "cardSpaces", "cardSpaces_space", "cardSpaceProposals", "calendarSpaces", "personSpaces",
        "personSpaces_space", "meetings_spaces_delete",
        // v21-database-markers: one-time passes recorded in the database (N5).
        "databaseMarkers", "recordingIntents", "recordingContinuations", "pendingContinuation"
    ])
    /// Existing objects a later migration replaces (v13 narrows the transcript index trigger).
    private let redefined: Set<String> = ["notes_fts_update"]

    func testV8BackfillAddsOnlyOneStepAndPreservesAllExistingSchemaAndRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("text-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("since.sqlite")
        let before: (schema: [Row], tables: [String: [Row]]) = try {
            let writer = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(writer, upTo: "v8-note-profiles")
            try writer.write { db in
                for index in 0..<96 {
                    let id = AppDatabase.noteID(for: "backfill-\(index)").uuidString
                    try db.execute(sql: """
                        INSERT INTO notes(id,plaudID,title,transcript) VALUES (?, ?, 'Legacy title', 'Legacy transcript');
                        INSERT INTO noteBodies(id,body,updatedAt) VALUES (?, ?, 'time');
                        INSERT INTO noteProfiles(id,tileColor,description,descriptionSeq,icon,iconSeq) VALUES (?, 'teal', ?, 7, 'emoji:🔥', 9);
                        INSERT INTO noteTitles(id,title,seq) VALUES (?, 'Manual title', 11);
                        INSERT INTO noteSummaries(id,body,writtenAt) VALUES (?, 'Summary only', 'time');
                        """, arguments: [id, "backfill-\(index)", id, "Сохранённая заметка \(index)", id, index.isMultiple(of: 2) ? "Rivet" : nil, id, id])
                }
                // A calendar card's text must not become an app search result.
                let calendarID = UUID().uuidString
                try db.execute(sql: "INSERT INTO meetings(id) VALUES (?); INSERT INTO noteBodies(id,body) VALUES (?, 'calendaronlyword')", arguments: [calendarID, calendarID])
            }
            // Snapshot after commit: FTS flushes its pending segments at transaction end.
            return try writer.read { (try schema($0), try tableRows($0)) }
        }()
        let app = try AppDatabase(url: url)
        try app.writer.write { db in
            let afterSchema = try schema(db)
            XCTAssertEqual(afterSchema.filter { !additions.contains($0["name"]) }, before.schema.filter { !redefined.contains($0["name"]) })
            XCTAssertEqual(Set(afterSchema.map { $0["name"] as String }).subtracting(before.schema.map { $0["name"] as String }), additions.subtracting(redefined))
            let afterTables = try tableRows(db)
            let rebuiltShadowTables: Set<String> = ["notes_fts_config", "notes_fts_data", "notes_fts_idx"]
            for (name, rows) in before.tables where !rebuiltShadowTables.contains(name) {
                XCTAssertEqual(afterTables[name], rows, name)
            }
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT v FROM notes_fts_config WHERE k = 'secure-delete'"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteText_fts"), 96)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteText_fts WHERE noteText_fts MATCH 'замет*'"), 96)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteText_fts WHERE noteText_fts MATCH 'riv*'"), 48)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteText_fts WHERE noteText_fts MATCH 'calendaronlyword'"), 0)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"),
                ["v1-notes", "v2-notes-search", "v3-meetings", "v4-note-titles", "v5-note-summaries", "v6-note-bodies", "v7-note-links", "v8-note-profiles", "v9-note-text-search", "v10-documents", "v11-people", "v12-promises", "v13-lookup-indexes", "v14-companies", "v15-company-logos", "v16-promise-comments", "v17-promise-statuses", "v18-owner-profile", "v19-note-bodies-search", "v20-spaces", "v22-recording-intents", "v23-call-notes", "v24-recording-continuations", "v25-recording-edits", "v26-promise-quote-sources", "v27-continuation-pieces", "v28-sync-meetings", "v29-sync-reset", "v30-fts-secure-delete", "v31-sync-audio", "v32-sync-dirty", "v33-sync-archive", "v34-sync-items", "v35-promise-event-ids", expectedLatestAppMigrationID])
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts,rank) VALUES ('integrity-check',1); INSERT INTO noteText_fts(noteText_fts) VALUES ('integrity-check')")
        }
        try app.writer.close()
        let reopened = try AppDatabase(url: url)
        XCTAssertEqual(try reopened.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteText_fts") }, 96)
    }

    @MainActor func testBothLegacySearchResponsesAreIdenticalAcrossIndexMigrationOnTheSameData() throws {
        let app = try AppDatabase(url: nil)
        let note = try XCTUnwrap(app.save(recording: syntheticRecord("migration-response", "2026-11-03T08:00:00", title: "Legacy"), transcript: "**legacy** café transcript"))
        try app.notesModel.setBody("notesonlyword", for: note.id)
        try app.updateCard(note.id, description: "Rivet")
        // Restore only this temporary fixture to v8, retaining the real consumer instance.
        try app.writer.write { db in
            for row in try schema(db) where additions.subtracting(redefined).contains(row["name"]) && row["type"] as String == "trigger" {
                let name: String = row["name"]
                try db.execute(sql: "DROP TRIGGER \(name.quotedDatabaseIdentifier)")
            }
            try db.execute(sql: "DROP TABLE noteText_fts; DELETE FROM grdb_migrations WHERE identifier='v9-note-text-search'")
        }
        let queries = ["legacy", "cafe", "notesonlyword", "Rivet", "legacy notesonlyword", ""]
        let server = MCPServer(database: app, now: { Date(timeIntervalSince1970: 1_800_000_000) }, timeZone: .gmt)
        let wireBefore = try queries.map { try encoded(server.call("list_meetings", ["query": $0])) }
        let before = try queries.map { try app.search($0) }
        let pagesBefore = try queries.map { try app.search($0, from: nil, to: nil, after: nil, limit: 100).results }
        try AppDatabase.migrator.migrate(app.writer)
        for (index, query) in queries.enumerated() {
            XCTAssertEqual(try encoded(server.call("list_meetings", ["query": query])), wireBefore[index], query)
            XCTAssertEqual(try app.search(query), before[index], query)
            XCTAssertEqual(try app.search(query, from: nil, to: nil, after: nil, limit: 100).results, pagesBefore[index], query)
        }
    }

    @MainActor func testMCPServerStillDoesNotFindNotesDescriptionOrSummaryWords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-text-search-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("since.sqlite")
        let app = try AppDatabase(url: url)
        let note = try XCTUnwrap(app.save(recording: syntheticRecord("mcp-text-search", "2026-11-03T08:00:00", title: "Legacy"), transcript: "legacy transcript"))
        let server = MCPServer(url: url)
        var expected = try server.call("list_meetings", ["query": "legacy"])
        var row = try XCTUnwrap((expected["meetings"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["hasNotes"] as? Bool, false)
        try app.notesModel.setBody("notesonlyword", for: note.id)
        // Adds Notes presence metadata; title/transcript search and every
        // other response field must stay identical when only Notes change.
        row["hasNotes"] = true; expected["meetings"] = [row]
        XCTAssertEqual(try encoded(server.call("list_meetings", ["query": "legacy"])), try encoded(expected))
        try app.updateCard(note.id, description: "Rivet")
        _ = try await app.setSummary(id: note.id, markdown: "summaryonlyword")
        for query in ["notesonlyword", "Rivet", "summaryonlyword"] {
            let response = try server.call("list_meetings", ["query": query])
            XCTAssertEqual((response["meetings"] as? [[String: Any]])?.count, 0, query)
        }
    }

    private func encoded(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }
    private func schema(_ db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: "SELECT type,name,tbl_name,\(legacySchemaSQL) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name")
    }
    private func tableRows(_ db: Database) throws -> [String: [Row]] {
        var result: [String: [Row]] = [:]
        for name in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name <> 'grdb_migrations' ORDER BY name") {
            let withoutRowid = try Bool.fetchOne(db, sql: "SELECT wr FROM pragma_table_list WHERE name=?", arguments: [name]) ?? false
            let columns = name == "notes" ? legacyNoteColumns : "*"
            let projection = withoutRowid ? columns : "rowid," + columns
            result[name] = try Row.fetchAll(db, sql: "SELECT \(projection) FROM \(name.quotedDatabaseIdentifier) ORDER BY 1")
        }
        return result
    }
}
