import XCTest
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class NotesAppendFailureTests: XCTestCase {
    private func fixture(_ editor: NSTextView) throws -> (MeetDatabase, NotesModel, UUID, AppendTestClock) {
        let db = try MeetDatabase(url: nil), clock = AppendTestClock()
        let model = NotesModel(database: db, now: Date.init, schedule: clock.schedule)
        db.notesModel = model
        let note = try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "Transcript"))
        try model.setBody("Owner", for: note.id)
        editor.allowsUndo = true
        try model.mountTestEditor(editor, to: note.id)
        return (db, model, note.id, clock)
    }
    private func storedBody(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }

    func testDeclinedAppendAndPollRetryPreserveOwnerUndoHistoryAndCoalescing() async throws {
        let editor = DecliningAppendTextView()
        let (db, model, id, clock) = try fixture(editor)
        defer { withExtendedLifetime(db) {} }
        editor.insertText(" edit", replacementRange: NSRange(location: 5, length: 0))
        editor.breakUndoCoalescing()
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        let breaks = editor.coalescingBreaks
        let ownerTimers = clock.pendingCount
        editor.declinesAppend = true
        for _ in 0..<2 {
            do {
                _ = try await model.appendNotes(id, text: "Agent")
                XCTFail("Every refused call must attempt insertion, never report alreadyAdded")
            } catch MeetReadError.invalid {}
            XCTAssertEqual(try model.body(for: id), "Owner edit")
            XCTAssertEqual(model.copyText(for: id), "Owner edit")
            XCTAssertEqual(try storedBody(db, id), "Owner")
            XCTAssertEqual(clock.pendingCount, ownerTimers, "A rejected block has no accepted poll to schedule")
        }
        clock.advance(0.25)
        XCTAssertEqual(editor.string, "Owner edit")
        XCTAssertNil(model.error, "A cancelled rejected append must not fail again from a poll")
        XCTAssertEqual(editor.coalescingBreaks, breaks)
        XCTAssertTrue(undo.isUndoRegistrationEnabled)
        XCTAssertTrue(undo.canUndo)
        editor.declinesAppend = false
        undo.undo()
        XCTAssertEqual(editor.string, "Owner")
        try model.flush()
        XCTAssertEqual(try storedBody(db, id), "Owner")
        try model.closeEditor()
        clock.advance(1)
        let reopened = NSTextView()
        try model.mountTestEditor(reopened, to: id)
        XCTAssertEqual(reopened.string, "Owner")
        XCTAssertEqual(try model.body(for: id), "Owner")
        XCTAssertEqual(model.copyText(for: id), "Owner")
        let retried = try await model.appendNotes(id, text: "Agent")
        XCTAssertEqual(retried, .added)
        XCTAssertEqual(reopened.string, "Owner\n\nAgent")
        XCTAssertEqual(try storedBody(db, id), "Owner\n\nAgent")
    }

    func testRefusedNewBlockPreservesEarlierAcceptedIMEQueueAndItsPoll() async throws {
        let editor = DecliningAppendTextView()
        let (db, model, id, clock) = try fixture(editor)
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 5, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let accepted = try await model.appendNotes(id, text: "Accepted")
        XCTAssertEqual(accepted, .added)
        let owner = editor.string, expected = owner + "\n\nAccepted"
        XCTAssertEqual(clock.pendingCount, 1)
        editor.unmarkText()
        let timersBeforeRefusal = clock.pendingCount // Includes owner autosave triggered by unmarkText.
        editor.declinesAppend = true
        do {
            _ = try await model.appendNotes(id, text: "Rejected")
            XCTFail("New block was refused before insertion")
        } catch MeetReadError.invalid {}
        XCTAssertEqual(editor.string, owner)
        XCTAssertEqual(try model.body(for: id), expected)
        XCTAssertEqual(model.copyText(for: id), expected)
        XCTAssertEqual(try storedBody(db, id), expected)
        XCTAssertEqual(clock.pendingCount, timersBeforeRefusal, "The earlier accepted IME poll and owner timers must remain active")
        try model.flush()
        XCTAssertEqual(try storedBody(db, id), expected)
        editor.declinesAppend = false
        let selection = editor.selectedRanges
        clock.advance(0.25)
        XCTAssertEqual(editor.string, expected, "Only the accepted block drains through the preserved poll")
        XCTAssertEqual(editor.selectedRanges, selection)
        XCTAssertEqual(clock.pendingCount, 0)
        try model.closeEditor()
        let reopened = NSTextView()
        try model.mountTestEditor(reopened, to: id)
        XCTAssertEqual(reopened.string, expected)
        XCTAssertEqual(model.copyText(for: id), expected)
        let retried = try await model.appendNotes(id, text: "Rejected")
        XCTAssertEqual(retried, .added)
        XCTAssertEqual(reopened.string, expected + "\n\nRejected")
        XCTAssertEqual(try storedBody(db, id), reopened.string)
    }

    func testAcceptedEditorAndIMEAppendsReportSaveFailureWithoutThrowingOrDuplicating() async throws {
        for marked in [false, true] {
            let editor = NSTextView()
            let (db, model, id, clock) = try fixture(editor)
            if marked {
                editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 5, length: 0))
                XCTAssertTrue(editor.hasMarkedText())
            }
            let ownerText = editor.string, selection = editor.selectedRanges
            try await db.writer.write {
                try $0.execute(sql: "CREATE TRIGGER fail_append_save BEFORE INSERT ON noteBodies BEGIN SELECT RAISE(ABORT, 'append save blocked'); END")
            }
            let result = try await model.appendNotes(id, text: "Agent")
            XCTAssertEqual(result, .added)
            XCTAssertTrue(try XCTUnwrap(model.error).contains("append save blocked"))
            XCTAssertEqual(editor.selectedRanges, selection)
            XCTAssertEqual(editor.string, marked ? ownerText : ownerText + "\n\nAgent")
            XCTAssertEqual(editor.hasMarkedText(), marked)
            XCTAssertEqual(try model.body(for: id), ownerText + "\n\nAgent")
            let oldBody = try await db.writer.read {
                try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString])
            }
            XCTAssertEqual(oldBody, "Owner", "The failed upsert did not commit")
            let repeated = try await model.appendNotes(id, text: "Agent")
            XCTAssertEqual(repeated, .alreadyAdded)
            XCTAssertNotNil(model.error, "A duplicate must not hide an unresolved save error")
            try await db.writer.write { try $0.execute(sql: "DROP TRIGGER fail_append_save") }
            if marked { editor.unmarkText(); clock.advance(0.25) }
            try model.flush()
            XCTAssertNil(model.error)
            XCTAssertEqual(editor.string, ownerText + "\n\nAgent")
            try model.closeEditor()
            XCTAssertEqual(try model.body(for: id), ownerText + "\n\nAgent")
        }
    }

    func testClosedAppendStillThrowsWhenPersistenceFailsBeforeAcceptance() async throws {
        let editor = NSTextView()
        let (db, model, id, _) = try fixture(editor)
        try model.closeEditor()
        try await db.writer.write {
            try $0.execute(sql: "CREATE TRIGGER fail_closed_append BEFORE INSERT ON noteBodies BEGIN SELECT RAISE(ABORT, 'closed append blocked'); END")
        }
        do {
            _ = try await model.appendNotes(id, text: "Agent")
            XCTFail("A closed-card failure before acceptance must still throw")
        } catch is DatabaseError {}
        XCTAssertEqual(try model.body(for: id), "Owner")
    }
}

@MainActor private final class DecliningAppendTextView: NSTextView {
    private let history = UndoManager()
    var declinesAppend = false
    private(set) var coalescingBreaks = 0
    override var undoManager: UndoManager? { history }
    override func breakUndoCoalescing() {
        coalescingBreaks += 1
        super.breakUndoCoalescing()
    }
    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        declinesAppend ? false : super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }
}
