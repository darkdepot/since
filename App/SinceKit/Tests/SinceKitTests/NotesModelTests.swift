import XCTest
import AppKit
import SwiftUI
import GRDB
import MarkdownEngine
import Combine
@testable import MeetKit

@MainActor private final class NotesTestClock {
    var time: TimeInterval = 0
    struct Job { let id: UUID; let due: TimeInterval; let action: @MainActor () -> Void }
    var jobs: [Job] = []
    func schedule(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        let id = UUID(); jobs.append(Job(id: id, due: time + delay, action: action))
        return { [weak self] in self?.jobs.removeAll { $0.id == id } }
    }
    func advance(_ interval: TimeInterval) {
        let end = time + interval
        while let next = jobs.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            time = next.due; jobs.removeAll { $0.id == next.id }; next.action()
        }
        time = end
    }
}

@MainActor final class NotesModelTests: XCTestCase {
    private func fixture() throws -> (MeetDatabase, NotesModel, NSTextView, NotesTestClock, UUID) {
        let db = try MeetDatabase(url: nil), clock = NotesTestClock(), id = UUID()
        let model = NotesModel(database: db, now: { Date(timeIntervalSince1970: clock.time) }, schedule: clock.schedule)
        db.notesModel = model
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        editor.allowsUndo = true
        try model.mountTestEditor(editor, to: id)
        return (db, model, editor, clock, id)
    }
    private func stored(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func waitForSave(_ model: NotesModel) async throws {
        for _ in 0..<100 where model.isDirty { try await Task.sleep(for: .milliseconds(1)) }
    }
    func testDebounceAndContinuousTypingPersistTheEditorWithinOneSecond() async throws {
        let (db, model, editor, clock, id) = try fixture()
        editor.insertText("Привет", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(model.isDirty); XCTAssertEqual(model.buffer, "Привет")
        clock.advance(0.49); XCTAssertNil(try stored(db, id))
        clock.advance(0.01); XCTAssertEqual(try stored(db, id), "Привет")
        for _ in 0..<3 {
            for _ in 0..<10 { editor.insertText("a", replacementRange: editor.selectedRange()); clock.advance(0.1) }
            // Continuous edits have not reached the debounce, but the hard deadline has fired.
            XCTAssertEqual(try stored(db, id), editor.string)
        }
        try await waitForSave(model)
        XCTAssertFalse(model.isDirty)
        editor.insertText("last", replacementRange: editor.selectedRange())
        try model.flush()
        XCTAssertEqual(try stored(db, id), editor.string)
    }
    func testSaveReadsCurrentEditorAtWriteTimeAndEmptyBodyRetainsRow() async throws {
        let (db, model, editor, clock, id) = try fixture()
        editor.insertText("first", replacementRange: NSRange(location: 0, length: 0))
        editor.string = "newest"
        clock.advance(0.5)
        XCTAssertEqual(try stored(db, id), "newest")
        editor.insertText("", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        clock.advance(0.5)
        XCTAssertEqual(try stored(db, id), "")
        try await waitForSave(model)
        XCTAssertFalse(model.isDirty)
        try await db.writer.read {
            XCTAssertEqual(try String.fetchOne($0, sql: "SELECT id FROM noteBodies"), id.uuidString)
            XCTAssertFalse(try XCTUnwrap(String.fetchOne($0, sql: "SELECT updatedAt FROM noteBodies")).isEmpty)
        }
    }
    func testCloseForTabAndCardChangesFlushesBeforeReturning() throws {
        let (db, model, editor, clock, id) = try fixture()
        editor.insertText("tab", replacementRange: NSRange(location: 0, length: 0))
        try model.closeEditor()
        XCTAssertEqual(try stored(db, id), "tab"); XCTAssertNil(model.cardID)
        try model.mountTestEditor(editor, to: id)
        editor.insertText(" card", replacementRange: editor.selectedRange())
        let next = NSTextView(); next.string = "other"
        let nextID = UUID(); try model.mountTestEditor(next, to: nextID)
        XCTAssertEqual(try stored(db, id), "tab card"); XCTAssertEqual(model.cardID, nextID)
        clock.advance(2); XCTAssertNil(try stored(db, nextID))
    }
    func testBackgroundAndTerminationFlushWithoutPause() throws {
        for event in [NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification] {
            let (db, model, editor, _, id) = try fixture()
            editor.insertText("exit", replacementRange: NSRange(location: 0, length: 0))
            NotificationCenter.default.post(name: event, object: nil)
            XCTAssertEqual(try stored(db, id), "exit"); XCTAssertFalse(model.isDirty)
        }
    }
    func testWindowCloseFlushesOnlyItsOwnEditor() throws {
        let (db, model, editor, _, id) = try fixture()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = editor
        defer { window.close() }
        editor.insertText("window", replacementRange: NSRange(location: 0, length: 0))
        let other = NSWindow(); other.isReleasedWhenClosed = false
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: other)
        XCTAssertNil(try stored(db, id))
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(try stored(db, id), "window"); XCTAssertFalse(model.isDirty)
    }
    func testDeleteAndResetCancelDelayedSaveAndImportDoesNotResurrectBody() async throws {
        for reset in [false, true] {
            let (db, model, editor, clock, _) = try fixture()
            let recording = try syntheticRecord("notes-deletion", "2026-11-03T08:00:00")
            let note = try XCTUnwrap(db.save(recording: recording, transcript: "searchable"))
            try model.closeEditor(); try model.mountTestEditor(editor, to: note.id)
            editor.insertText("unsaved", replacementRange: NSRange(location: 0, length: 0))
            try model.flush()
            editor.insertText(" more", replacementRange: editor.selectedRange())
            if reset { try await model.deleteLocalData() } else { try await model.delete(note) }
            clock.advance(3)
            XCTAssertNil(try stored(db, note.id)); XCTAssertNil(model.cardID)
            _ = try db.save(recording: recording, transcript: "reimport")
            XCTAssertNil(try stored(db, note.id))
        }
    }
    func testMeetModelSelectionFlushesPendingEditorBeforeChangingCard() throws {
        let db = try MeetDatabase(url: nil)
        let first = try XCTUnwrap(db.save(recording: syntheticRecord("first-notes", "2026-11-03T08:00:00"), transcript: "first"))
        let second = try XCTUnwrap(db.save(recording: syntheticRecord("second-notes", "2026-11-03T09:00:00"), transcript: "second"))
        let meet = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(Date()))
        meet.selectedID = first.id
        let notes = try XCTUnwrap(meet.notesModel), editor = NSTextView()
        try notes.mountTestEditor(editor, to: first.id)
        editor.insertText("Pending card text", replacementRange: NSRange(location: 0, length: 0))
        meet.selectedID = second.id
        XCTAssertEqual(try stored(db, first.id), "Pending card text")
        XCTAssertNil(notes.cardID)
    }
    func testQueuedAutosaveCannotOverwriteLatestFlushOrResurrectDeletedNotes() async throws {
        let (db, model, editor, clock, id) = try fixture()
        editor.insertText("old", replacementRange: NSRange(location: 0, length: 0))
        model.autosave()
        editor.insertText(" latest", replacementRange: editor.selectedRange())
        try model.closeEditor()
        clock.advance(2)
        XCTAssertEqual(try stored(db, id), "old latest")
        let record = try syntheticRecord("queued-delete", "2026-11-03T08:00:00")
        let note = try XCTUnwrap(db.save(recording: record, transcript: "recording"))
        try model.mountTestEditor(editor, to: note.id)
        editor.insertText(" queued", replacementRange: editor.selectedRange())
        model.autosave()
        try await model.delete(note)
        clock.advance(2)
        XCTAssertNil(try stored(db, note.id))
    }
    func testFailedDeleteOrResetRetainsDirtyEditorForRetry() async throws {
        for reset in [false, true] {
            let (db, model, editor, clock, _) = try fixture()
            let recording = try syntheticRecord("failed-notes-delete", "2026-11-03T08:00:00")
            let note = try XCTUnwrap(db.save(recording: recording, transcript: "recording"))
            try model.closeEditor(); try model.mountTestEditor(editor, to: note.id)
            editor.insertText("saved", replacementRange: NSRange(location: 0, length: 0)); try model.flush()
            editor.insertText(" pending", replacementRange: editor.selectedRange())
            try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER fail_body_delete BEFORE DELETE ON noteBodies BEGIN SELECT RAISE(ABORT, 'synthetic deletion failure'); END") }
            do {
                if reset { try await model.deleteLocalData() } else { try await model.delete(note) }
                XCTFail("Expected synthetic deletion failure")
            } catch { XCTAssertTrue(error is DatabaseError) }
            XCTAssertEqual(model.cardID, note.id)
            XCTAssertEqual(model.buffer, "saved pending")
            XCTAssertTrue(model.isDirty)
            try await db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_body_delete") }
            try model.flush()
            clock.advance(2)
            XCTAssertEqual(try stored(db, note.id), "saved pending")
        }
    }
    func testTypingWhileDirtyDoesNotPublishTheWholeBufferPerCharacter() throws {
        let (db, model, editor, _, _) = try fixture()
        defer { withExtendedLifetime(db) {} }
        editor.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(model.isDirty); XCTAssertFalse(model.isEmpty)
        // Everything a view can read from the model.
        let subscription = ObservedValues { (model.isDirty, model.isEmpty, model.hasCopyableText, model.error, model.page, model.cardID, model.documentID) }
        for _ in 0..<100 { editor.insertText("b", replacementRange: editor.selectedRange()) }
        XCTAssertEqual(subscription.changeCount, 0)
        XCTAssertEqual(model.buffer, "a" + String(repeating: "b", count: 100))
        XCTAssertTrue(model.isDirty)
        try model.flush()
    }
    func testUnopenedCardWritesThroughModelWithoutAView() throws {
        let (db, model, _, _, _) = try fixture()
        let id = UUID(); try model.setBody("saved", for: id)
        XCTAssertEqual(try model.body(for: id), "saved")
        try model.setBody("", for: id); XCTAssertEqual(try stored(db, id), "")
    }
}

final class NotesDatabaseTests: XCTestCase {
    func testFreshAndEveryPriorSchemaUpgradeKeepsTranscriptSearchAndAddsStrictBodies() throws {
        for version in ["v1-notes", "v2-notes-search", "v3-meetings", "v4-note-titles", "v5-note-summaries"] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let path = folder.appendingPathComponent("meet.sqlite")
            do {
                let writer = try DatabaseQueue(path: path.path)
                try MeetDatabase.migrator.migrate(writer, upTo: version)
                try writer.write { try $0.execute(sql: "INSERT INTO notes(id, title, transcript) VALUES (?, 'Title', 'Сначала transcript')", arguments: [UUID().uuidString]) }
            }
            let db = try MeetDatabase(url: path)
            try checkSchema(db)
            try db.writer.write {
                XCTAssertEqual(try Int.fetchOne($0, sql: "SELECT count(*) FROM notes_fts WHERE notes_fts MATCH 'transcript'"), 1)
                try $0.execute(sql: "INSERT INTO notes_fts(notes_fts, rank) VALUES ('integrity-check', 1)")
            }
        }
        try checkSchema(MeetDatabase(url: nil))
    }
    private func checkSchema(_ database: MeetDatabase) throws {
        try database.writer.read {
            XCTAssertEqual(try Int.fetchOne($0, sql: "SELECT strict FROM pragma_table_list WHERE name = 'noteBodies'"), 1)
            let columns = try Row.fetchAll($0, sql: "PRAGMA table_info(noteBodies)")
            XCTAssertEqual(columns.map { $0["name"] as String }, ["id", "body", "updatedAt"])
            XCTAssertTrue(columns.allSatisfy { $0["type"] as String == "TEXT" && $0["notnull"] as Int == 1 })
            XCTAssertTrue(try Row.fetchAll($0, sql: "PRAGMA foreign_key_list(noteBodies)").isEmpty)
        }
    }
}
