import XCTest
import GRDB
@testable import MeetKit

@MainActor final class AgentSummaryTests: XCTestCase {
    let now = calendarDate("2026-11-11T12:00:00Z")
    func note(_ db: MeetDatabase, _ id: String, at date: Date? = nil) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: id, name: "Recording", start: date ?? now.addingTimeInterval(-3600), duration: 60), transcript: "stored transcript"))
    }
    func seed(_ db: MeetDatabase, event: CalendarEvent) throws {
        let meeting = MeetMeeting(event: event)
        try db.writer.write { database in
            try database.execute(sql: "INSERT INTO meetings(id,calendarItemExternalID,calendarID,title,start,end,attendees) VALUES (?,?,?,?,?,?,?)", arguments: [meeting.id.uuidString, event.calendarItemExternalID, event.calendarID, event.title, meeting.start, meeting.end, "[]"])
        }
    }
    func testReplacementHasAppTimestampAndCalendarOnlyPrefixSearchNeverSearchesSummary() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("summary", now.addingTimeInterval(-7200), title: "Встреча хранилища")
        try seed(db, event: event)
        let first = try await db.setSummary(id: event.meetingID, markdown: "Old summary")
        let second = try await db.setSummary(id: event.meetingID, markdown: "## Replacement\nSummary secretword")
        XCTAssertNotEqual(first.writtenAt, second.writtenAt)
        XCTAssertGreaterThan(try XCTUnwrap(PlaudTime.parseUTC(second.writtenAt)), try XCTUnwrap(PlaudTime.parseUTC(first.writtenAt)))
        XCTAssertEqual(try db.summary(event.meetingID)?.body, second.body)
        let s = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
        let details = try s.call("get_meeting", ["meeting": event.meetingID.uuidString.lowercased()])
        XCTAssertEqual(details["summary"] as? String, second.body)
        XCTAssertEqual(details["writtenAt"] as? String, second.writtenAt)
        let plain = meetingEvent("no-summary", now.addingTimeInterval(-3600), title: event.title)
        try seed(db, event: plain)
        for query in ["", "встреч*", "хранил встреч"] {
            let rows = try XCTUnwrap(s.call("list_meetings", ["query": query])["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [event.meetingID.uuidString])
            XCTAssertEqual(rows[0]["hasSummary"] as? Bool, true)
        }
        XCTAssertTrue(try XCTUnwrap(s.call("list_meetings", ["query": "secretword"])["meetings"] as? [[String: Any]]).isEmpty)
        XCTAssertTrue(try db.search("secretword").isEmpty)
        do { try await db.setSummary(id: UUID(), markdown: "No creation"); XCTFail("Expected operation to reject") } catch {}
    }
    func testEveryIdentityChangeMovesSummaryAtomicallyAndUnlinkLeavesRecordingText() async throws {
        for operation in ["link", "attach", "import", "reconcile"] {
            let db = try MeetDatabase(url: nil)
            let event = meetingEvent(operation, now.addingTimeInterval(-1800))
            try seed(db, event: event)
            let recording = try note(db, operation, at: event.start)
            let summary = try await db.setSummary(id: event.meetingID, markdown: "Text for \(operation)")
            var notifications: [CardIDChange] = []
            db.notesModel.onCardIDChange { change in
                XCTAssertNil(try? db.summary(change.from))
                XCTAssertEqual(try? db.summary(change.to)?.body, summary.body)
                XCTAssertTrue((try? db.meetingSnapshot().links.contains { $0.noteID == change.to }) == true)
                notifications.append(change)
            }
            let source = MeetingTestSource([event])
            let reconciler = MeetingReconciler(source: source, database: db)
            let context = ReconcileContext(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: [])
            switch operation {
            case "link": try await db.link(noteID: recording.id, to: event)
            case "attach": try await db.attach(noteID: recording.id, to: event.meetingID)
            case "import": try await reconciler.linkImported(noteID: recording.id, start: recording.date, timeZone: .gmt, disabledIDs: [])
            default: _ = try await reconciler.reconcile(context)
            }
            if operation == "link" { try await db.link(noteID: recording.id, to: event) }
            if operation == "attach" { try await db.attach(noteID: recording.id, to: event.meetingID) }
            XCTAssertEqual(notifications, [.init(from: event.meetingID, to: recording.id)], operation)
            XCTAssertNil(try db.summary(event.meetingID))
            XCTAssertEqual(try db.summary(recording.id)?.body, summary.body)
            _ = try await reconciler.reconcile(context)
            let s = MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt)
            XCTAssertEqual(try s.call("get_meeting", ["meeting": event.meetingID.uuidString])["summary"] as? String, summary.body)
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            let calendars = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now.addingTimeInterval(-3600)))
            let upcoming = try await AgentMeetingService(database: db, calendars: calendars).respond(["operation": "upcoming"])
            let rows = try XCTUnwrap(upcoming["meetings"] as? [[String: Any]])
            XCTAssertEqual(rows.first?["id"] as? String, recording.id.uuidString)
            XCTAssertEqual(rows.first?["summary"] as? String, summary.body)
            if ["import", "reconcile"].contains(operation) {
                await source.update([meetingEvent(operation, event.start, allDay: true)])
                _ = try await reconciler.reconcile(context)
                XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
                XCTAssertEqual(try db.summary(recording.id)?.body, summary.body)
                XCTAssertNil(try db.summary(event.meetingID))
            }
            try await db.delete(recording)
            XCTAssertNil(try db.summary(recording.id))
        }
    }
    func testBothConflictOrdersPreserveNewerAndLabelOlderAndDeleteLocalDataErasesSummary() async throws {
        for sourceNewer in [true, false] {
            let db = try MeetDatabase(url: nil)
            let event = meetingEvent("conflict", now.addingTimeInterval(-3600))
            try seed(db, event: event)
            let recording = try note(db, "conflict")
            let oldTime = "2026-11-10T10:00:00.000Z", newTime = "2026-11-11T10:00:00.000Z"
            try await db.writer.write { database in
                try MeetDatabase.store(.init(id: event.meetingID, body: "Calendar body", writtenAt: sourceNewer ? newTime : oldTime), in: database)
                try MeetDatabase.store(.init(id: recording.id, body: "Recording body", writtenAt: sourceNewer ? oldTime : newTime), in: database)
            }
            try await db.attach(noteID: recording.id, to: event.meetingID)
            let expected = (sourceNewer ? "Calendar body" : "Recording body") + "\n\n---\n\nEarlier summary (\(oldTime))\n\n" + (sourceNewer ? "Recording body" : "Calendar body")
            XCTAssertEqual(try db.summary(recording.id)?.body, expected)
            XCTAssertEqual(try db.summary(recording.id)?.writtenAt, newTime)
            try await db.deleteLocalData()
            XCTAssertTrue(try db.summaries().isEmpty)
        }
    }
    func testFailedTransferRollsBackLinkAndRegisteredTextAndDoesNotNotify() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("atomic-summary", now)
        try seed(db, event: event)
        let recording = try note(db, "atomic-summary")
        _ = try await db.setSummary(id: event.meetingID, markdown: "Keep")
        try await db.writer.write { database in
            try database.execute(sql: "CREATE TABLE extraText(id TEXT PRIMARY KEY, body TEXT); INSERT INTO extraText VALUES (?, 'Future editor buffer');", arguments: [event.meetingID.uuidString])
        }
        db.notesModel.register(CardTextTable(name: "extraText", move: { database, from, to in
            try database.execute(sql: "UPDATE extraText SET id = ? WHERE id = ?", arguments: [to.uuidString, from.uuidString])
            throw MeetReadError.invalid("Transfer refused")
        }, erase: { database, id in try database.execute(sql: "DELETE FROM extraText WHERE id = ?", arguments: [id.uuidString]) }, hasText: { _, _ in false }))
        var notified = false
        db.notesModel.onCardIDChange { _ in notified = true }
        do { try await db.link(noteID: recording.id, to: event); XCTFail("Expected operation to reject") } catch {}
        XCTAssertFalse(notified)
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try db.summary(event.meetingID)?.body, "Keep")
        XCTAssertNil(try db.summary(recording.id))
        let remainingID = try await db.writer.read { try String.fetchOne($0, sql: "SELECT id FROM extraText") }
        XCTAssertEqual(remainingID, event.meetingID.uuidString)
    }
    func testRegisteredCardTextDeletionAndResetAreAtomic() async throws {
        let db = try MeetDatabase(url: nil)
        let a = try note(db, "registry-a"), b = try note(db, "registry-b")
        try await db.writer.write { database in
            try database.execute(sql: "CREATE TABLE extraText(id TEXT PRIMARY KEY, body TEXT); INSERT INTO extraText VALUES (?, 'a'), (?, 'b'), (?, 'orphan')", arguments: [a.id.uuidString, b.id.uuidString, UUID().uuidString])
        }
        db.notesModel.register(CardTextTable(name: "extraText", move: { _, _, _ in }, erase: { database, id in
            try database.execute(sql: "DELETE FROM extraText WHERE id = ?", arguments: [id.uuidString])
        }, hasText: { _, _ in false }))
        _ = try await db.setSummary(id: a.id, markdown: "a")
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_extra_erase BEFORE DELETE ON extraText BEGIN SELECT RAISE(ABORT, 'erase rejected'); END") }
        do { try await db.delete(a); XCTFail("Expected operation to reject") } catch {}
        XCTAssertNotNil(try db.note(a.id))
        XCTAssertEqual(try db.summary(a.id)?.body, "a")
        XCTAssertFalse(try db.isDeleted(a.plaudID))
        do { try await db.deleteLocalData(); XCTFail("Expected operation to reject") } catch {}
        XCTAssertEqual(try db.notes().count, 2)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER reject_extra_erase") }
        try await db.delete(a)
        let countAfterDelete = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM extraText") }
        XCTAssertEqual(countAfterDelete, 2)
        XCTAssertNil(try db.summary(a.id))
        try await db.deleteLocalData()
        let countAfterReset = try await db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM extraText") }
        XCTAssertEqual(countAfterReset, 0)
    }

    func testReconcileRetainsMissingCalendarMeetingWithSummary() async throws {
        let db = try MeetDatabase(url: nil)
        let event = meetingEvent("old-calendar", now.addingTimeInterval(-7 * 86400))
        try seed(db, event: meetingEvent("unprotected", now.addingTimeInterval(-7 * 86400)))
        try seed(db, event: event)
        _ = try await db.setSummary(id: event.meetingID, markdown: "Authored content")
        let source = MeetingTestSource([])
        _ = try await MeetingReconciler(source: source, database: db).reconcile(.init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-90 * 86400), lastReconcile: nil, startup: true, disabledIDs: []))
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [event.meetingID])
        XCTAssertEqual(try db.summary(event.meetingID)?.body, "Authored content")
    }
}
