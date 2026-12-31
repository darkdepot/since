import XCTest
import AppKit
import GRDB
@testable import SinceKit

@MainActor final class AppendTestClock {
    private struct Job { let id: UUID; let due: Double; let action: @MainActor () -> Void }
    private var time = 0.0
    private var jobs: [Job] = []
    func schedule(_ delay: Double, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        let id = UUID(); jobs.append(Job(id: id, due: time + delay, action: action))
        return { [weak self] in self?.jobs.removeAll { $0.id == id } }
    }
    func advance(_ duration: Double) {
        let end = time + duration
        while let job = jobs.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            time = job.due; jobs.removeAll { $0.id == job.id }; job.action()
        }
        time = end
    }
    var pendingCount: Int { jobs.count }
}

@MainActor final class NotesAppendTests: XCTestCase {
    private func fixture() throws -> (AppDatabase, NotesModel, NoteRecord, AppendTestClock) {
        let db = try AppDatabase(url: nil), clock = AppendTestClock()
        let model = NotesModel(database: db, now: Date.init, schedule: clock.schedule)
        db.notesModel = model
        let note = try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "original"))
        return (db, model, note, clock)
    }
    private func stored(_ db: AppDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func append(_ model: NotesModel, _ id: UUID, _ text: String, _ expected: AppendNotesResult,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = try await model.appendNotes(id, text: text)
        XCTAssertEqual(result, expected, file: file, line: line)
    }
    func testClosedAppendTrimsAndPreservesOwnerTextAndOnlyDeduplicatesTheFinalBlock() async throws {
        let (db, model, note, _) = try fixture()
        try await append(model, note.id, " \n Agent \n\t", .added)
        XCTAssertEqual(try stored(db, note.id), "Agent")
        let timestamp = try await db.writer.read { try String.fetchOne($0, sql: "SELECT updatedAt FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString]) }
        try await append(model, note.id, "Agent", .alreadyAdded)
        let afterRepeat = try await db.writer.read { try String.fetchOne($0, sql: "SELECT updatedAt FROM noteBodies WHERE id = ?", arguments: [note.id.uuidString]) }
        XCTAssertEqual(afterRepeat, timestamp)
        try model.setBody("Owner\n\nAgent \n\t", for: note.id)
        try await append(model, note.id, "Agent", .alreadyAdded)
        try model.setBody("Edited above\n\nAgent", for: note.id)
        try await append(model, note.id, "Agent", .alreadyAdded)
        try model.setBody("Edited above\n\nAgent\nOwner after", for: note.id)
        try await append(model, note.id, "Agent", .added)
        XCTAssertEqual(try stored(db, note.id), "Edited above\n\nAgent\nOwner after\n\nAgent")
        try model.setBody("prefix Agent", for: note.id)
        try await append(model, note.id, "Agent", .added)
        XCTAssertEqual(try stored(db, note.id), "prefix Agent\n\nAgent")
    }
    func testNoSuchMeetingAndEmptyInputNeverCreateAnOrphanBody() async throws {
        let (db, model, _, _) = try fixture(), missing = UUID()
        try await append(model, missing, "Agent", .noSuchMeeting)
        XCTAssertNil(try stored(db, missing))
        do { _ = try await model.appendNotes(missing, text: " \n\t"); XCTFail("Empty input must be rejected") }
        catch { guard case CardReadError.invalid = error else { return XCTFail("Unexpected error: \(error)") } }
        XCTAssertNil(try stored(db, missing))
    }
    func testNativeAppendAfterCarriageReturnKeepsEverySeparatorAndRemainsIdempotent() async throws {
        let (db, model, note, _) = try fixture(), editor = NSTextView()
        try model.setBody("Owner\r", for: note.id); try model.mountTestEditor(editor, to: note.id)
        try await append(model, note.id, "Agent", .added)
        XCTAssertEqual(Array(editor.string.utf16), Array("Owner\r\n\nAgent".utf16))
        XCTAssertEqual(try stored(db, note.id), "Owner\r\n\nAgent")
        try await append(model, note.id, "Agent", .alreadyAdded)
    }
    func testClosedAppendAfterCarriageReturnUsesTheSameLiteralBlockBoundary() async throws {
        let (db, model, note, _) = try fixture()
        try model.setBody("Owner\r", for: note.id)
        try await append(model, note.id, "Agent", .added)
        XCTAssertEqual(try stored(db, note.id), "Owner\r\n\nAgent")
        try await append(model, note.id, "Agent", .alreadyAdded)
    }
    func testIMEQueueDeduplicatesPersistsLogicalBodyAndDrainsInOrderAtQuarterSecond() async throws {
        let (db, model, note, clock) = try fixture(), editor = NSTextView()
        try model.setBody("Owner ", for: note.id); try model.mountTestEditor(editor, to: note.id)
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let selection = editor.selectedRange()
        try await append(model, note.id, "First", .added)
        try await append(model, note.id, "First", .alreadyAdded)
        try await append(model, note.id, "Second", .added)
        XCTAssertEqual(editor.string, "Owner に")
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(try stored(db, note.id), "Owner に\n\nFirst\n\nSecond")
        XCTAssertEqual(try model.body(for: note.id), "Owner に\n\nFirst\n\nSecond")
        clock.advance(0.25)
        XCTAssertEqual(editor.string, "Owner に")
        editor.insertText("日本", replacementRange: editor.markedRange())
        model.autosave()
        XCTAssertEqual(try stored(db, note.id), "Owner 日本\n\nFirst\n\nSecond")
        clock.advance(0.24); XCTAssertEqual(editor.string, "Owner 日本")
        let committedSelection = editor.selectedRange()
        clock.advance(0.01)
        XCTAssertEqual(editor.string, "Owner 日本\n\nFirst\n\nSecond")
        XCTAssertEqual(editor.selectedRange(), committedSelection)
        XCTAssertEqual(try stored(db, note.id), editor.string)
        clock.advance(2)
        XCTAssertEqual(editor.string, "Owner 日本\n\nFirst\n\nSecond")
    }
    func testCloseAndCardSwitchFlushPendingIMEExactlyOnce() async throws {
        for switchCard in [false, true] {
            let (db, model, note, clock) = try fixture(), editor = NSTextView()
            try model.mountTestEditor(editor, to: note.id)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            try await append(model, note.id, "Agent", .added)
            if switchCard { try model.mountTestEditor(NSTextView(), to: UUID()) }
            else { try model.closeEditor() }
            clock.advance(1)
            XCTAssertEqual(try stored(db, note.id), "に\n\nAgent")
            try model.closeEditor(); try model.mountTestEditor(NSTextView(), to: note.id)
            clock.advance(1)
            XCTAssertEqual(try model.body(for: note.id), "に\n\nAgent")
            try await append(model, note.id, "Agent", .alreadyAdded)
        }
    }
    func testChangeCardsDuringIMEFlushesAndClearsQueueEvenForAnUnrelatedChange() async throws {
        for move in [false, true] {
            let (db, model, note, clock) = try fixture(), editor = NSTextView(), destination = UUID()
            try model.mountTestEditor(editor, to: note.id)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            try await append(model, note.id, "Agent", .added)
            try await model.changeCards { _, texts in if move { try texts.move(from: note.id, to: destination) } }
            let id = move ? destination : note.id
            XCTAssertNil(model.cardID)
            XCTAssertEqual(model.page?.id, id)
            XCTAssertEqual(model.page?.editorText, "に\n\nAgent")
            clock.advance(1)
            try model.mountTestEditor(NSTextView(), to: id)
            clock.advance(1)
            XCTAssertEqual(try stored(db, id), "に\n\nAgent")
            if move { XCTAssertNil(try stored(db, note.id)) }
        }
    }
    func testDeleteAndResetCancelPendingIMEAndItsPollWithoutResurrectingText() async throws {
        for reset in [false, true] {
            let (db, model, note, clock) = try fixture(), editor = NSTextView()
            try model.mountTestEditor(editor, to: note.id)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            try await append(model, note.id, "Agent", .added)
            if reset { try await model.deleteLocalData() } else { try await model.delete(note) }
            editor.unmarkText(); clock.advance(2)
            XCTAssertNil(try stored(db, note.id)); XCTAssertNil(model.cardID)
            XCTAssertEqual(clock.pendingCount, 0)
            try await append(model, note.id, "Agent", .noSuchMeeting)
        }
    }
    func testFailedDeleteRestoresTheIMEQueueAndFailedMoveDoesNotDropIt() async throws {
        for deletion in [false, true] {
            let (db, model, note, clock) = try fixture(), editor = NSTextView()
            try model.mountTestEditor(editor, to: note.id)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            try await append(model, note.id, "Agent", .added)
            if deletion {
                try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER fail_ime_delete BEFORE DELETE ON noteBodies BEGIN SELECT RAISE(ABORT, 'rollback'); END") }
            }
            do {
                if deletion { try await model.delete(note) }
                else { try await model.changeCards { _, texts in try texts.move(from: note.id, to: UUID()); throw CalendarTestError.failed } }
                XCTFail("Expected rollback")
            } catch {}
            if !deletion {
                XCTAssertNil(model.cardID)
                XCTAssertEqual(model.page?.editorText, "に\n\nAgent")
                try model.mountTestEditor(editor, to: note.id)
            }
            // Deletion/navigation are document boundaries and may commit the
            // composition. The owner's next edit must still retain the tail.
            editor.insertText("日本", replacementRange: NSRange(location: 0, length: 1)); clock.advance(0.5)
            try model.flush()
            XCTAssertEqual(editor.string, "日本\n\nAgent")
            XCTAssertEqual(try stored(db, note.id), editor.string)
        }
    }
    func testOldMeetingIDUsesTheSharedResolverAndUpdatesTheMountedUnattachedPage() async throws {
        let (db, model, note, _) = try fixture()
        let event = meetingEvent("Linked", note.date), owner = UUID()
        try await db.link(noteID: note.id, to: event)
        try model.mountPage(owner: owner, id: note.id)
        try await append(model, event.meetingID, "Agent", .added)
        XCTAssertEqual(model.page?.editorText, "Agent")
        XCTAssertEqual(try stored(db, note.id), "Agent")
        XCTAssertNil(try stored(db, event.meetingID))
    }
    func testAppendWaitsForIdentityCommitAndLateEditorReleaseCannotResurrectTheSource() async throws {
        let (db, model, note, _) = try fixture(), editor = NSTextView()
        let event = meetingEvent("Moving", note.date)
        try AgentSummaryTests().seed(db, event: event)
        try model.mountTestEditor(editor, to: event.meetingID)
        let originalPage = try XCTUnwrap(model.page)
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await append(model, event.meetingID, "First", .added)
        let entered = expectation(description: "identity transaction held after moving the body")
        let gate = AppendIdentityGate(entered)
        defer { gate.release.signal() }
        try await db.writer.write { database in
            database.add(function: DatabaseFunction("hold_append_move", argumentCount: 0) { _ in gate.hold(); return 0 })
            try database.execute(sql: "CREATE TRIGGER hold_append_move BEFORE DELETE ON noteBodies BEGIN SELECT hold_append_move(); END")
        }
        let move = Task { try await db.attach(noteID: note.id, to: event.meetingID) }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertNil(model.cardID, "Queued native document must retire before the writer suspends")
        model.releaseEditor(owner: originalPage.owner, id: originalPage.id, document: originalPage.document)
        let addition = Task { try await model.appendNotes(event.meetingID, text: "Second") }
        await Task.yield()
        gate.release.signal()
        try await move.value
        let result = try await addition.value
        XCTAssertEqual(result, .added)
        XCTAssertNil(try stored(db, event.meetingID))
        XCTAssertEqual(try stored(db, note.id), "に\n\nFirst\n\nSecond")
        XCTAssertEqual(model.page?.id, note.id)
        XCTAssertEqual(model.page?.editorText, "に\n\nFirst\n\nSecond")
    }
}

private final class AppendIdentityGate: @unchecked Sendable {
    private let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func hold() { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
}
