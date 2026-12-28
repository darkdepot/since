import XCTest
import GRDB
@testable import MeetKit

@MainActor final class DocumentStorageTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    private func recording(_ db: MeetDatabase, _ key: String, at date: Date? = nil) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: "Recording \(key)", start: date ?? now.addingTimeInterval(-3600), duration: 60), transcript: "transcript"))
    }
    private func meeting(_ db: MeetDatabase, _ key: String) throws -> CalendarEvent {
        let event = meetingEvent(key, now.addingTimeInterval(-7200))
        try AgentSummaryTests().seed(db, event: event)
        return event
    }
    private func count(_ db: MeetDatabase, _ table: String) throws -> Int {
        try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)") ?? 0 }
    }
    private func context() -> ReconcileContext {
        .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: [])
    }

    func testMigrationCreatesThreeStrictTablesWithUniqueCardLink() throws {
        let db = try MeetDatabase(url: nil)
        XCTAssertTrue(MeetDatabase.migrator.migrations.contains("v10-documents"))
        try db.writer.read { database in
            for table in ["documents", "documentMeetings", "documentVersions"] {
                XCTAssertEqual(try Int.fetchOne(database, sql: "SELECT strict FROM pragma_table_list WHERE name = ?", arguments: [table]), 1, table)
            }
            XCTAssertEqual(try Row.fetchAll(database, sql: "PRAGMA table_info(documents)").map { $0["name"] as String },
                           ["id", "title", "body", "icon", "iconColor", "revision", "createdAt", "updatedAt"])
            XCTAssertEqual(try Row.fetchAll(database, sql: "PRAGMA table_info(documentMeetings)").map { $0["name"] as String },
                           ["documentID", "cardID", "position"])
            XCTAssertEqual(try Row.fetchAll(database, sql: "PRAGMA table_info(documentVersions)").map { $0["name"] as String },
                           ["documentID", "revision", "body", "supersededAt"])
        }
        let event = try meeting(db, "unique")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Plan", at: now)
        XCTAssertThrowsError(try db.writer.write {
            try $0.execute(sql: "INSERT INTO documentMeetings(documentID, cardID, position) VALUES (?, ?, 9)",
                           arguments: [document.id.uuidString, event.meetingID.uuidString])
        })
    }

    func testCreateReadBodyRevisionAndMetadataWithoutRevision() throws {
        let db = try MeetDatabase(url: nil)
        let event = try meeting(db, "create")
        let created = try db.createDocument(meeting: event.meetingID.uuidString, title: "  Prep  ", body: "# Agenda",
                                            icon: .lucide("file-text", color: .indigo), at: now)
        XCTAssertEqual(created.title, "Prep")
        XCTAssertEqual(created.body, "# Agenda")
        XCTAssertEqual(created.revision, 1)
        XCTAssertEqual(created.meetings, [event.meetingID])
        XCTAssertEqual(created.icon, "lucide:file-text"); XCTAssertEqual(created.iconColor, "indigo")
        XCTAssertEqual(created.createdAt, MeetDatabase.timestamp(now)); XCTAssertEqual(created.updatedAt, created.createdAt)
        XCTAssertEqual(try db.document(created.id), created)

        let same = try db.saveDocumentBody(created.id, body: "# Agenda", at: now.addingTimeInterval(10))
        XCTAssertEqual(same, created, "The same body changes nothing")
        XCTAssertEqual(try count(db, "documentVersions"), 0)

        let saved = try db.saveDocumentBody(created.id, body: "# Agenda\n- item", at: now.addingTimeInterval(20))
        XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(saved.updatedAt, MeetDatabase.timestamp(now.addingTimeInterval(20)))
        XCTAssertEqual(try db.documentVersion(created.id, revision: 1), "# Agenda")

        let renamed = try db.updateDocument(created.id, title: "Prep v2", icon: .emoji("📄"), at: now.addingTimeInterval(30))
        XCTAssertEqual(renamed.revision, 2, "Title and icon do not change revision")
        XCTAssertEqual(renamed.title, "Prep v2"); XCTAssertEqual(renamed.icon, "emoji:📄"); XCTAssertNil(renamed.iconColor)
        let cleared = try db.updateDocument(created.id, icon: .clear)
        XCTAssertNil(cleared.icon); XCTAssertEqual(cleared.title, "Prep v2"); XCTAssertEqual(cleared.revision, 2)
        XCTAssertThrowsError(try db.updateDocument(created.id, title: "two\nlines"))

        let other = try recording(db, "other")
        let attached = try db.attachDocument(created.id, toMeeting: other.id.uuidString)
        XCTAssertEqual(attached.meetings, [event.meetingID, other.id])
        XCTAssertEqual(attached.revision, 2, "Links do not change revision")
        XCTAssertEqual(try db.attachDocument(created.id, toMeeting: other.id.uuidString).meetings, [event.meetingID, other.id])
        XCTAssertEqual(try count(db, "documentMeetings"), 2)
    }

    func testVersionsExpireSixtyMinutesAfterReplacement() throws {
        let db = try MeetDatabase(url: nil)
        let event = try meeting(db, "versions")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, body: "one", at: now)
        try db.saveDocumentBody(document.id, body: "two", at: now)                              // rev 1 superseded at +0
        try db.saveDocumentBody(document.id, body: "three", at: now.addingTimeInterval(1800))  // rev 2 superseded at +30m
        XCTAssertEqual(try db.documentVersion(document.id, revision: 1), "one")
        XCTAssertEqual(try db.documentVersion(document.id, revision: 2), "two")
        try db.saveDocumentBody(document.id, body: "four", at: now.addingTimeInterval(3660))   // +61m
        XCTAssertNil(try db.documentVersion(document.id, revision: 1), "Older than 60 minutes after replacement")
        XCTAssertEqual(try db.documentVersion(document.id, revision: 2), "two")
        XCTAssertEqual(try db.documentVersion(document.id, revision: 3), "three")
        XCTAssertEqual(try db.document(document.id)?.body, "four")
        XCTAssertEqual(try db.document(document.id)?.revision, 4)
    }

    func testDeletedDocumentIsNeverResurrectedByLaterWrites() throws {
        let db = try MeetDatabase(url: nil)
        let event = try meeting(db, "deleted")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, body: "text", at: now)
        try db.saveDocumentBody(document.id, body: "text 2", at: now)
        try db.deleteDocument(document.id)
        XCTAssertThrowsError(try db.saveDocumentBody(document.id, body: "late autosave")) { XCTAssertEqual($0 as? DocumentError, .notFound) }
        XCTAssertThrowsError(try db.updateDocument(document.id, title: "late")) { XCTAssertEqual($0 as? DocumentError, .notFound) }
        XCTAssertThrowsError(try db.attachDocument(document.id, toMeeting: event.meetingID.uuidString)) { XCTAssertEqual($0 as? DocumentError, .notFound) }
        XCTAssertThrowsError(try db.deleteDocument(document.id)) { XCTAssertEqual($0 as? DocumentError, .notFound) }
        XCTAssertNil(try db.document(document.id))
        for table in ["documents", "documentMeetings", "documentVersions"] { XCTAssertEqual(try count(db, table), 0, table) }
    }

    func testAttachingRecordingMovesLinksWithoutDuplicatesAfterItsOwnDocumentsInOrder() async throws {
        let db = try MeetDatabase(url: nil)
        let event = try meeting(db, "move")
        let note = try recording(db, "move", at: event.start)
        let a = try db.createDocument(meeting: event.meetingID.uuidString, title: "A", at: now)
        let b = try db.createDocument(meeting: event.meetingID.uuidString, title: "B", at: now)
        let c = try db.createDocument(meeting: note.id.uuidString, title: "C", at: now)
        try db.attachDocument(a.id, toMeeting: note.id.uuidString)   // A already on the recording: no duplicate
        let d = try db.createDocument(meeting: event.meetingID.uuidString, title: "D", at: now)
        XCTAssertEqual(try db.documents(forCard: event.meetingID).map(\.title), ["A", "B", "D"])
        XCTAssertEqual(try db.documents(forCard: note.id).map(\.title), ["C", "A"])

        try await db.link(noteID: note.id, to: event)
        XCTAssertEqual(try db.documents(forCard: note.id).map(\.title), ["C", "A", "B", "D"])
        XCTAssertTrue(try db.documents(forCard: event.meetingID).isEmpty)
        XCTAssertEqual(try db.document(a.id)?.meetings, [note.id])
        XCTAssertEqual(try db.document(b.id)?.meetings, [note.id])
        XCTAssertEqual(try db.document(c.id)?.meetings, [note.id])
        XCTAssertEqual(try db.document(d.id)?.meetings, [note.id])
        XCTAssertEqual(try count(db, "documentMeetings"), 4)
        let positions = try await db.writer.read { try Int64.fetchAll($0, sql: "SELECT position FROM documentMeetings WHERE cardID = ? ORDER BY position", arguments: [note.id.uuidString]) }
        XCTAssertEqual(Set(positions).count, 4, "Positions stay distinct after the move")
        // The calendar id still resolves to the recording card.
        XCTAssertEqual(try db.attachDocument(d.id, toMeeting: event.meetingID.uuidString).meetings, [note.id])
        XCTAssertEqual(try db.documents(forCard: note.id).map(\.title), ["C", "A", "B", "D"])
    }

    func testTwoRecordingsOfOneEventAreTwoCards() async throws {
        let db = try MeetDatabase(url: nil)
        let event = try meeting(db, "two")
        let first = try recording(db, "two-1", at: event.start), second = try recording(db, "two-2", at: event.start.addingTimeInterval(60))
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Shared prep", at: now)
        try await db.link(noteID: first.id, to: event)
        try await db.link(noteID: second.id, to: event)
        XCTAssertEqual(try db.documents(forCard: first.id).map(\.id), [document.id])
        XCTAssertTrue(try db.documents(forCard: second.id).isEmpty)
        let own = try db.createDocument(meeting: second.id.uuidString, title: "Second only", at: now)
        XCTAssertEqual(try db.document(own.id)?.meetings, [second.id])
        XCTAssertThrowsError(try db.createDocument(meeting: event.meetingID.uuidString)) {
            guard case MeetReadError.ambiguous = $0 else { return XCTFail("Expected ambiguous, got \($0)") }
        }
    }

    func testErasingLastLinkDeletesDocumentInTheSameTransactionAndReportsIt() async throws {
        let db = try MeetDatabase(url: nil)
        let first = try recording(db, "erase-1"), second = try recording(db, "erase-2")
        let only = try db.createDocument(meeting: first.id.uuidString, title: "Only first", at: now)
        try db.saveDocumentBody(only.id, body: "versioned", at: now)
        let shared = try db.createDocument(meeting: first.id.uuidString, title: "Shared", at: now)
        try db.attachDocument(shared.id, toMeeting: second.id.uuidString)
        let erased = try await db.notesModel.changeCards { _, texts in
            try texts.erase(first.id)
            XCTAssertEqual(texts.erasedDocumentIDs, [only.id])
        }
        XCTAssertEqual(erased, [only.id])
        XCTAssertNil(try db.document(only.id))
        XCTAssertNil(try db.documentVersion(only.id, revision: 1))
        XCTAssertEqual(try db.document(shared.id)?.meetings, [second.id])
        // Deleting the recording itself uses the same registered erase.
        try await db.delete(second)
        XCTAssertNil(try db.document(shared.id))
        for table in ["documents", "documentMeetings", "documentVersions"] { XCTAssertEqual(try count(db, table), 0, table) }
    }

    func testDetachingLastMeetingDeletesTheDocument() throws {
        let db = try MeetDatabase(url: nil)
        let first = try recording(db, "detach-1"), second = try recording(db, "detach-2")
        let document = try db.createDocument(meeting: first.id.uuidString, title: "Doc", at: now)
        try db.attachDocument(document.id, toMeeting: second.id.uuidString)
        XCTAssertFalse(try db.detachDocument(document.id, fromCard: first.id))
        XCTAssertEqual(try db.document(document.id)?.meetings, [second.id])
        XCTAssertTrue(try db.detachDocument(document.id, fromCard: second.id))
        XCTAssertNil(try db.document(document.id))
    }

    func testAccountResetClearsAllThreeTables() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try recording(db, "reset")
        let document = try db.createDocument(meeting: note.id.uuidString, body: "one", at: now)
        try db.saveDocumentBody(document.id, body: "two", at: now)
        try await db.deleteLocalData()
        for table in ["documents", "documentMeetings", "documentVersions"] { XCTAssertEqual(try count(db, table), 0, table) }
    }

    func testReconcileKeepsDeletedCalendarMeetingThatOnlyHasADocument() async throws {
        let db = try MeetDatabase(url: nil)
        let withDocument = try meeting(db, "Doc"), empty = try meeting(db, "Empty")
        let document = try db.createDocument(meeting: withDocument.meetingID.uuidString, title: "Keep", at: now)
        _ = try await MeetingReconciler(source: MeetingTestSource(), database: db).reconcile(context())
        XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.id)), [withDocument.meetingID])
        XCTAssertEqual(try db.document(document.id)?.meetings, [withDocument.meetingID])
        XCTAssertFalse(try db.meetingSnapshot().meetings.contains { $0.id == empty.meetingID })
    }
}
