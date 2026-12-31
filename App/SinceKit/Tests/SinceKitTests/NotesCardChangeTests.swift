import XCTest
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class NotesCardChangeTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    private func context() -> ReconcileContext {
        .init(now: now, timeZone: .gmt, firstLaunch: now.addingTimeInterval(-86400), lastReconcile: nil, startup: true, disabledIDs: [])
    }
    private func stored(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    func testAllFourPathsFlushUnsavedNativeTextAndNotifyAfterTheLinkAndBothTextsCommit() async throws {
        for path in ["link", "attach", "autoLinkImported", "reconcile"] {
            let db = try MeetDatabase(url: nil), model = db.notesModel
            let event = meetingEvent(path, now.addingTimeInterval(-7200))
            try AgentSummaryTests().seed(db, event: event)
            let note = try AgentSummaryTests().note(db, path, at: event.start)
            try model.setBody("Meeting", for: event.meetingID); try model.setBody("Recording", for: note.id)
            let editor = NSTextView(); try model.mountTestEditor(editor, to: event.meetingID)
            editor.insertText(" unsaved", replacementRange: NSRange(location: 7, length: 0))
            XCTAssertTrue(model.isDirty)
            var notifications: [CardIDChange] = []
            model.onCardIDChange { change in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertNil(try? self.stored(db, event.meetingID))
                XCTAssertEqual(try? self.stored(db, note.id), "Recording\n\nMeeting unsaved")
                XCTAssertEqual(try? db.meetingSnapshot().links.first?.noteID, note.id)
                notifications.append(change)
            }
            let reconciler = MeetingReconciler(source: MeetingTestSource([event]), database: db)
            switch path {
            case "link": try await db.link(noteID: note.id, to: event)
            case "attach": try await db.attach(noteID: note.id, to: event.meetingID)
            case "autoLinkImported": try await reconciler.linkImported(noteID: note.id, start: note.date, timeZone: .gmt, disabledIDs: [])
            default: _ = try await reconciler.reconcile(context())
            }
            XCTAssertEqual(notifications, [.init(from: event.meetingID, to: note.id)], path)
            XCTAssertEqual(model.page?.id, note.id)
            XCTAssertEqual(model.page?.editorText, "Recording\n\nMeeting unsaved")
            let replacement = NSTextView(); try model.mountTestEditor(replacement, to: note.id)
            // A timer/observer belonging to the old editor cannot resurrect its id.
            editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "stale ")
            model.autosave(); try model.flush()
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertNil(try stored(db, event.meetingID))
            XCTAssertEqual(try stored(db, note.id), replacement.string)
        }
    }
    func testReassignmentAndAutomaticUnlinkKeepBothBodiesWithTheRecording() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let event = meetingEvent("First", now.addingTimeInterval(-7200)), other = meetingEvent("Other", now.addingTimeInterval(-3600))
        try AgentSummaryTests().seed(db, event: event); try AgentSummaryTests().seed(db, event: other)
        let note = try AgentSummaryTests().note(db, "recording", at: event.start)
        try model.setBody("Recording", for: note.id); try model.setBody("First meeting", for: event.meetingID)
        try model.setBody("Second meeting", for: other.meetingID)
        try await db.link(noteID: note.id, to: event)
        try await db.link(noteID: note.id, to: other, kind: .auto)
        XCTAssertNil(try stored(db, event.meetingID)); XCTAssertNil(try stored(db, other.meetingID))
        XCTAssertEqual(try model.body(for: note.id), "Recording\n\nFirst meeting\n\nSecond meeting")
        let source = MeetingTestSource([meetingEvent("First", event.start, allDay: true), meetingEvent("Other", other.start, allDay: true)])
        _ = try await MeetingReconciler(source: source, database: db).reconcile(context())
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try model.body(for: note.id), "Recording\n\nFirst meeting\n\nSecond meeting")
        XCTAssertEqual(try model.body(for: event.meetingID), "")
        XCTAssertEqual(try model.body(for: other.meetingID), "")
    }
    func testReconcilePreservesDeletedCalendarEventsWithUnsavedNotesOrSummaryButDeletesEmptyRows() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let withNotes = meetingEvent("Notes", now.addingTimeInterval(-7200))
        let withSummary = meetingEvent("Summary", now.addingTimeInterval(-7200))
        let empty = meetingEvent("Empty", now.addingTimeInterval(-7200))
        for event in [withNotes, withSummary, empty] { try AgentSummaryTests().seed(db, event: event) }
        _ = try await db.setSummary(id: withSummary.meetingID, markdown: "Keep summary")
        try model.setBody("", for: empty.meetingID)
        let editor = NSTextView(); try model.mountTestEditor(editor, to: withNotes.meetingID)
        editor.insertText("Unsaved notes", replacementRange: NSRange(location: 0, length: 0))
        _ = try await MeetingReconciler(source: MeetingTestSource(), database: db).reconcile(context())
        XCTAssertEqual(Set(try db.meetingSnapshot().meetings.map(\.id)), [withNotes.meetingID, withSummary.meetingID])
        XCTAssertEqual(try stored(db, withNotes.meetingID), "Unsaved notes")
        XCTAssertEqual(try db.summary(withSummary.meetingID)?.body, "Keep summary")
    }
    func testFeedSelectionFollowsTheRecordingWithoutUsingTheAttachPickerAndKeepsNotesTab() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let event = meetingEvent("Follow", now.addingTimeInterval(-7200))
        try AgentSummaryTests().seed(db, event: event)
        let note = try AgentSummaryTests().note(db, "follow", at: event.start)
        let meet = MeetModel(source: ImportSource([[]]), database: db,
            preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), timeZone: .gmt, now: { self.now })
        meet.selectedID = event.meetingID; meet.selectedTab = .notes
        let editor = NSTextView(); try model.mountTestEditor(editor, to: event.meetingID)
        editor.insertText("Unsaved", replacementRange: NSRange(location: 0, length: 0))
        try await db.autoLinkImported(noteID: note.id, events: [event], enabledIDs: ["a"])
        for _ in 0..<100 where meet.selectedID != note.id { try await Task.sleep(for: .milliseconds(5)) }
        meet.refreshFeed(now: now, timeZone: .gmt)
        XCTAssertEqual(meet.selectedID, note.id); XCTAssertEqual(meet.selectedNote?.id, note.id)
        XCTAssertEqual(meet.selectedTab, .notes)
        XCTAssertEqual(try stored(db, note.id), "Unsaved")
    }
    func testBodyMoveFailureRollsBackTheLinkAndEveryRegisteredTableWithoutNotification() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let event = meetingEvent("Atomic", now.addingTimeInterval(-7200))
        try AgentSummaryTests().seed(db, event: event)
        let note = try AgentSummaryTests().note(db, "atomic")
        try model.setBody("Source", for: event.meetingID); try model.setBody("Target", for: note.id)
        _ = try await db.setSummary(id: event.meetingID, markdown: "Summary")
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER reject_body_move BEFORE DELETE ON noteBodies BEGIN SELECT RAISE(ABORT, 'move failure'); END") }
        var notified = false; model.onCardIDChange { _ in notified = true }
        do { try await db.attach(noteID: note.id, to: event.meetingID); XCTFail("Expected rollback") } catch {}
        XCTAssertFalse(notified); XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(try stored(db, event.meetingID), "Source"); XCTAssertEqual(try stored(db, note.id), "Target")
        XCTAssertEqual(try db.summary(event.meetingID)?.body, "Summary"); XCTAssertNil(try db.summary(note.id))
    }
}
