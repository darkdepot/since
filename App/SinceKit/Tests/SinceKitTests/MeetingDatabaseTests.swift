import AppKit
import XCTest
import GRDB
@testable import SinceKit

@MainActor final class MeetingDatabaseTests: XCTestCase {
    private let now = calendarDate("2026-11-10T12:00:00Z")

    private func linkPlaud(in database: AppDatabase, to event: CalendarEvent) async throws -> UUID {
        let recording = try PlaudRecording(id: "review", name: "Review", start: event.start, duration: 1200)
        let note = try XCTUnwrap(database.save(recording: recording, transcript: "Review draft"))
        try await database.link(noteID: note.id, to: event)
        return note.id
    }

    func testDeletingLastLocalRecordingWithBlankNotesLeavesOnlyPlaudInFeedAndAgentLookup() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Review meeting", now.addingTimeInterval(-7200))
        let plaud = try await linkPlaud(in: db, to: event)
        try db.updateCard(plaud, title: "Recording title")
        let server = MCPServer(database: db, now: { self.now }, timeZone: .gmt)
        for body in ["", " \t\n\u{00a0} "] {
            let id = UUID()
            try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start)
            try await db.attachRecording(id, recoveredStart: event.start)
            let note = try XCTUnwrap(db.note(RecordingNote.id(id)))
            try db.notesModel.setBody(body, for: event.meetingID)
            try await db.commitNoteDeletion(note, at: now)

            let snapshot = try db.meetingSnapshot()
            XCTAssertTrue(snapshot.linkedCalendarPages.isEmpty)
            let feed = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: .distantPast, now: now, timeZone: .gmt)
            XCTAssertEqual(feed.map(\.id), [plaud])
            XCTAssertEqual(ResolvedMeetings(snapshot: snapshot).titlesByMeeting[event.meetingID], "Recording title")
            let result = try server.call("get_meeting", ["meeting": event.meetingID.uuidString])
            XCTAssertEqual(result["id"] as? String, plaud.uuidString)
            XCTAssertNil(result["ambiguous"])
            let stored = try await db.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [event.meetingID.uuidString])
            }
            XCTAssertEqual(stored, body)
        }
    }

    func testBlankCalendarNotesKeepLocalAndPlaudSeparateAndAmbiguous() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Planning", now.addingTimeInterval(-7200))
        let plaud = try await linkPlaud(in: db, to: event)
        let id = UUID()
        try await db.beginRecording(id, for: CalendarMeeting(event: event), at: event.start)
        try await db.attachRecording(id, recoveredStart: event.start)
        let expected = Set([plaud, RecordingNote.id(id)])
        let server = MCPServer(database: db, now: { self.now }, timeZone: .gmt)

        for body in [nil, "", " \n\t"] {
            if let body { try db.notesModel.setBody(body, for: event.meetingID) }
            let snapshot = try db.meetingSnapshot()
            let resolver = MeetingCardResolver(snapshot: snapshot)
            XCTAssertEqual(Set(resolver.cards.map(\.id)), expected)
            let feed = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: .distantPast, now: now, timeZone: .gmt)
            XCTAssertEqual(feed.map(\.id), [RecordingNote.id(id)])
            XCTAssertThrowsError(try server.call("get_meeting", ["meeting": event.meetingID.uuidString])) { error in
                guard case CardReadError.ambiguous(let cards) = error else { return XCTFail("Expected ambiguous, got \(error)") }
                XCTAssertEqual((error as? CardReadError)?.code, "ambiguous")
                XCTAssertEqual(Set(cards.map(\.id)), expected)
            }
        }
    }

    private func clearOpenPage(in db: AppDatabase, calendar: UUID, plaud: UUID) async throws -> (AppModel, NSWindow, NSTextView) {
        try db.notesModel.setBody("Agenda", for: calendar)
        let date = now
        let model = AppModel(source: ImportSource([[]]), database: db,
                              preferences: MemoryFeedPreferences(.distantPast), timeZone: .gmt, now: { date })
        let server = MCPServer(database: db, now: { date }, timeZone: .gmt)
        XCTAssertEqual(Set(model.feedItems.map(\.id)), [calendar, plaud])
        XCTAssertEqual(try server.call("get_meeting", ["meeting": calendar.uuidString])["id"] as? String, calendar.uuidString)
        model.selectedID = calendar
        model.selectedTab = .notes
        let (window, editor) = try await NotesEditorTests().mount(db.notesModel, id: calendar, text: "Agenda")

        editor.selectAll(nil)
        editor.deleteBackward(nil)
        try db.notesModel.flush()
        XCTAssertTrue(editor.string.isEmpty)
        for _ in 0..<100 where model.feedItem(calendar) != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.feedItems.map(\.id), [plaud])
        model.refreshFeed(now: now, timeZone: .gmt)
        XCTAssertEqual(model.selectedNote?.id, calendar)
        XCTAssertEqual(model.selectedTab, .notes)
        XCTAssertEqual(db.notesModel.cardID, calendar)
        return (model, window, editor)
    }

    func testClearingLinkedCalendarNotesKeepsTheEditorOpenUntilLeaving() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Agenda", now.addingTimeInterval(-7200))
        let plaud = try await linkPlaud(in: db, to: event)
        let calendar = event.meetingID
        let (model, window, editor) = try await clearOpenPage(in: db, calendar: calendar, plaud: plaud)
        defer { window.close() }

        editor.insertText("New agenda", replacementRange: editor.selectedRange())
        try db.notesModel.flush()
        for _ in 0..<100 where model.feedItem(calendar) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(model.feedItems.map(\.id)), [calendar, plaud])
        model.selectedID = nil
        XCTAssertNil(model.selectedNote)
        XCTAssertEqual(try db.notesModel.body(for: calendar), "New agenda")
        XCTAssertEqual(try db.notesModel.body(for: plaud), "")
    }

    func testEditsToClearedCalendarPageStayOnThatPageWhileAgentsResolvePlaud() async throws {
        let db = try AppDatabase(url: nil)
        let event = meetingEvent("Planning", now.addingTimeInterval(-7200))
        let plaud = try await linkPlaud(in: db, to: event)
        let calendar = event.meetingID
        try db.updateCard(plaud, title: "Recording", description: "Original", icon: .emoji("🎧"))
        let (model, window, _) = try await clearOpenPage(in: db, calendar: calendar, plaud: plaud)
        defer { window.close() }

        model.beginRenaming()
        model.titleDraft = "Calendar title"
        model.saveTitle()
        model.beginDescriptionEditing()
        model.descriptionDraft = "Calendar description"
        model.finishDescriptionEditing()
        XCTAssertTrue(model.setCardIcon(.emoji("📅")))
        try await model.saveLink(cardID: calendar, id: nil, url: "https://example.org/plan", title: "Plan")
        model.createDocument()

        let snapshot = try db.meetingSnapshot()
        XCTAssertEqual(snapshot.titles[calendar], "Calendar title")
        XCTAssertEqual(snapshot.profiles[calendar]?.description, "Calendar description")
        XCTAssertEqual(snapshot.profiles[calendar]?.icon, "emoji:📅")
        XCTAssertEqual(try db.links(for: calendar).map(\.title), ["Plan"])
        let document = try XCTUnwrap(model.documentPage)
        XCTAssertEqual(try db.document(document.id)?.meetings, [calendar])
        XCTAssertEqual(document.context, calendar)
        XCTAssertEqual(snapshot.titles[plaud], "Recording")
        XCTAssertEqual(snapshot.profiles[plaud]?.description, "Original")
        XCTAssertEqual(snapshot.profiles[plaud]?.icon, "emoji:🎧")
        XCTAssertTrue(try db.links(for: plaud).isEmpty)
        XCTAssertTrue(try db.documents(forCard: plaud).isEmpty)
        let server = MCPServer(database: db, now: { self.now }, timeZone: .gmt)
        let result = try server.call("get_meeting", ["meeting": calendar.uuidString])
        XCTAssertEqual(result["id"] as? String, plaud.uuidString)
        XCTAssertEqual(result["title"] as? String, "Recording")
        XCTAssertNil(result["ambiguous"])
    }

    func testMeetingSchemaAddsOnlyStrictTablesWithNeutralDefaults() throws {
        let database = try AppDatabase(url: nil)
        try database.writer.write { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA table_info(meetings)").map { $0["name"] as String }, ["id", "calendarItemExternalID", "occurrenceStart", "calendarID", "calendarTitle", "title", "start", "end", "attendees"])
            XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA table_info(noteMeetings)").map { $0["name"] as String }, ["noteID", "meetingID", "link"])
            for table in ["meetings", "noteMeetings"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT strict FROM pragma_table_list WHERE name = ?", arguments: [table]), 1)
                XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(table))").isEmpty)
                // Only the primary key is unique; v13 adds a plain meetingID lookup index on noteMeetings.
                XCTAssertEqual(try Row.fetchAll(db, sql: "PRAGMA index_list(\(table))").filter { $0["unique"] as Bool }.count, 1)
            }
            try db.execute(sql: "INSERT INTO meetings (id) VALUES ('default'); INSERT INTO meetings (id, calendarItemExternalID, occurrenceStart, calendarID, calendarTitle, title, start, end, attendees) VALUES ('null', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)")
            for row in try Row.fetchAll(db, sql: "SELECT * FROM meetings") {
                for column in ["calendarItemExternalID", "occurrenceStart", "calendarID", "calendarTitle", "title", "attendees"] { XCTAssertEqual(row[column] as String, "") }
                for column in ["start", "end"] { XCTAssertEqual(row[column] as String, "1970-01-01T00:00:00Z") }
            }
            try db.execute(sql: "INSERT INTO noteMeetings (noteID, meetingID, link) VALUES ('null', NULL, NULL)")
            let link = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM noteMeetings"))
            XCTAssertEqual(link["meetingID"] as String, ""); XCTAssertEqual(link["link"] as String, "")
        }
    }
    func testExistingV2DatabaseMigratesWithoutChangingNotesTombstonesOrSearch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("since.sqlite")
        let record = try PlaudRecording(id: "existing-v2", name: "Original searchable title", start: Date(timeIntervalSince1970: 1_793_000_000), duration: 1200)
        let before: [Row] = try {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let writer = try DatabaseQueue(path: url.path)
            try AppDatabase.migrator.migrate(writer, upTo: "v2-notes-search")
            return try writer.write { db in
                try db.execute(sql: "INSERT INTO notes (id, plaudID, title, start, durationSeconds, transcript) VALUES (?, ?, ?, ?, 1200, 'Unique migration transcript')",
                    arguments: [AppDatabase.noteID(for: record.id).uuidString, record.id, record.name, AppDatabase.timestamp(record.start)])
                try db.execute(sql: "INSERT INTO deletedPlaudIDs (id, plaudID) VALUES ('deleted', 'old-recording')")
                return try Self.v2State(db)
            }
        }()
        let reopened = try AppDatabase(url: url)
        try reopened.writer.write { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"), ["v1-notes", "v2-notes-search", "v3-meetings", "v4-note-titles", "v5-note-summaries", "v6-note-bodies", "v7-note-links", "v8-note-profiles", "v9-note-text-search", "v10-documents", "v11-people", "v12-promises", "v13-lookup-indexes", "v14-companies", "v15-company-logos", "v16-promise-comments", "v17-promise-statuses", "v18-owner-profile", "v19-note-bodies-search", "v20-spaces", "v22-recording-intents", "v23-call-notes", "v24-recording-continuations", "v25-recording-edits", "v26-promise-quote-sources", "v27-continuation-pieces", "v28-sync-meetings", "v29-sync-reset", "v30-fts-secure-delete", "v31-sync-audio", "v32-sync-dirty", "v33-sync-archive", "v34-sync-items", "v35-promise-event-ids", expectedLatestAppMigrationID])
            XCTAssertEqual(try Self.v2State(db), before)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM notes_fts WHERE notes_fts MATCH 'migration'"), 1)
            try db.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM meetings"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM noteMeetings"), 0)
        }
        XCTAssertEqual(try reopened.notes().first?.transcript, "Unique migration transcript")
    }
    private static func v2State(_ db: Database) throws -> [Row] {
        var result = try Row.fetchAll(db, sql: "SELECT type, name, \(legacySchemaSQL) FROM sqlite_master WHERE name IN ('notes', 'deletedPlaudIDs', 'sqlite_autoindex_notes_1', 'sqlite_autoindex_deletedPlaudIDs_1') ORDER BY name")
        result += try Row.fetchAll(db, sql: "SELECT \(legacyNoteColumns) FROM notes")
        result += try Row.fetchAll(db, sql: "SELECT * FROM deletedPlaudIDs")
        return result
    }
    func testLinkWritesAreAtomicAndUpdateOnlyChangedColumns() async throws {
        let database = try AppDatabase(url: nil)
        let now = calendarDate("2026-11-10T12:00:00Z")
        let event = meetingEvent("Atomic", now)
        let note = try XCTUnwrap(database.save(recording: PlaudRecording(id: "atomic", name: "Original", start: now, duration: 10), transcript: "Saved text"))
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_link BEFORE INSERT ON noteMeetings BEGIN SELECT RAISE(ABORT, 'rejected link'); END")
        }
        do { try await database.link(noteID: note.id, to: event); XCTFail("Expected operation to reject") } catch {}
        XCTAssertTrue(try database.meetingSnapshot().meetings.isEmpty)
        XCTAssertTrue(try database.meetingSnapshot().links.isEmpty)
        try await database.writer.write { try $0.execute(sql: "DROP TRIGGER reject_link") }
        try await database.link(noteID: note.id, to: event)
        try await database.writer.write { db in
            // Even an equal SET start=start fires UPDATE OF. It must never be issued for a title-only change.
            try db.execute(sql: "CREATE TRIGGER reject_start_write BEFORE UPDATE OF start ON meetings BEGIN SELECT RAISE(ABORT, 'unchanged start written'); END")
        }
        try await database.link(noteID: note.id, to: meetingEvent("Atomic", now, title: "Renamed"))
        XCTAssertEqual(try database.meetingSnapshot().meetings.first?.title, "Renamed")
        XCTAssertEqual(try database.notes().first?.title, "Original")
    }

}
