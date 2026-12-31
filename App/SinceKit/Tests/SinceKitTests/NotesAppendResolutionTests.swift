import XCTest
import AppKit
import GRDB
@testable import MeetKit

@MainActor final class NotesAppendResolutionTests: XCTestCase {
    private func history(_ db: MeetDatabase) throws -> UUID {
        try db.writer.write { database in
            let note = try database.makeStatement(sql: "INSERT INTO notes(id, plaudID, title, start) VALUES (?, ?, ?, ?)")
            let meeting = try database.makeStatement(sql: "INSERT INTO meetings(id, title, start, end) VALUES (?, ?, ?, ?)")
            var last = UUID()
            for index in 0..<3000 {
                last = UUID()
                try note.execute(arguments: [last.uuidString, "history-\(index)", "Recording \(index)", "2026-11-03T08:00:00Z"])
                try meeting.execute(arguments: [UUID().uuidString, "Calendar \(index)", "2026-11-03T08:00:00Z", "2026-11-03T09:00:00Z"])
            }
            return last
        }
    }

    func testClosedTenKilobyteAppendDoesNotLoadThreeThousandUnrelatedCards() async throws {
        let db = try MeetDatabase(url: nil), id = try history(db), model = db.notesModel
        let block = String(repeating: "Notes and decisions.\n", count: 500).trimmingCharacters(in: .whitespacesAndNewlines)
        let start = CFAbsoluteTimeGetCurrent()
        let result = try await model.appendNotes(id, text: block)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print("Notes append with 3000 recordings + 3000 meetings ms: \(elapsed)")
        XCTAssertEqual(result, .added)
        XCTAssertLessThan(elapsed, 50)
        XCTAssertEqual(try model.body(for: id), block)
    }

    func testMountedDuplicateDoesNotWaitForAnUnrelatedWriter() async throws {
        let db = try MeetDatabase(url: nil), id = try history(db), model = db.notesModel
        try model.setBody("Owner\n\nAgent", for: id)
        let editor = NSTextView()
        try model.mountTestEditor(editor, to: id)
        let entered = expectation(description: "unrelated write held")
        let gate = AppendResolutionGate(entered)
        defer { gate.release.signal() }
        let write = Task.detached {
            try await db.writer.write { database in
                try database.execute(sql: "UPDATE meetings SET title = title WHERE id = ?", arguments: [UUID().uuidString])
                gate.hold()
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        let result = try await model.appendNotes(id, text: "Agent")
        XCTAssertEqual(result, .alreadyAdded)
        XCTAssertTrue(gate.isPending, "An editor-only duplicate waited for the unrelated writer")
        XCTAssertEqual(editor.string, "Owner\n\nAgent")
        gate.release.signal()
        try await write.value
    }

    func testTargetedAppendKeepsRecordingPriorityAliasesAmbiguityAndDeletedRecordingRules() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let a = try XCTUnwrap(db.save(recording: syntheticRecord("target-a", "2026-11-03T08:00:00"), transcript: "a"))
        let b = try XCTUnwrap(db.save(recording: syntheticRecord("target-b", "2026-11-03T08:00:00"), transcript: "b"))
        let shared = meetingEvent("shared-target", a.date)
        try await db.link(noteID: a.id, to: shared)
        try await db.link(noteID: b.id, to: shared)
        do {
            _ = try await model.appendNotes(shared.meetingID, text: "Ambiguous")
            XCTFail("A shared calendar id must not choose a recording")
        } catch MeetReadError.ambiguous(let cards) {
            XCTAssertEqual(Set(cards.map(\.id)), [a.id, b.id])
        }
        XCTAssertEqual(try model.body(for: a.id), "")
        XCTAssertEqual(try model.body(for: b.id), "")
        try await model.delete(a)
        let deleted = try await model.appendNotes(a.id, text: "Do not resurrect")
        XCTAssertEqual(deleted, .noSuchMeeting)
        let alias = try await model.appendNotes(shared.meetingID, text: "Alias")
        XCTAssertEqual(alias, .added)
        XCTAssertEqual(try model.body(for: b.id), "Alias")
        XCTAssertEqual(try model.body(for: shared.meetingID), "")

        // A recording UUID takes priority even when a different recording
        // occupies a calendar row with that same UUID.
        let c = try XCTUnwrap(db.save(recording: syntheticRecord("target-c", "2026-11-03T10:00:00"), transcript: "c"))
        try await db.writer.write { database in
            try database.execute(sql: "INSERT INTO meetings(id, title) VALUES (?, 'Collision')", arguments: [c.id.uuidString])
            try database.execute(sql: "UPDATE noteMeetings SET meetingID = ? WHERE noteID = ?", arguments: [c.id.uuidString, b.id.uuidString])
        }
        let priority = try await model.appendNotes(c.id, text: "Recording")
        XCTAssertEqual(priority, .added)
        XCTAssertEqual(try model.body(for: c.id), "Recording")
        XCTAssertEqual(try model.body(for: b.id), "Alias")
        let unoccupied = try await model.appendNotes(shared.meetingID, text: "Calendar only")
        XCTAssertEqual(unoccupied, .added)
        XCTAssertEqual(try model.body(for: shared.meetingID), "Calendar only")
    }

    func testMountedMissingCardCannotUseTheEditorShortcutToCreateOrphanNotes() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel, missing = UUID()
        try model.mountTestEditor(NSTextView(), to: missing)
        let result = try await model.appendNotes(missing, text: "Agent")
        XCTAssertEqual(result, .noSuchMeeting)
        XCTAssertEqual(try model.body(for: missing), "")
        try model.closeEditor()
        let persisted = try await db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [missing.uuidString]) }
        XCTAssertNil(persisted)
    }

    func testIdentityTransactionInvalidatesTheMountedShortcutWhenTheCalendarCardDisappears() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let event = meetingEvent("removed-open", calendarDate("2026-11-03T08:00:00Z"))
        try AgentSummaryTests().seed(db, event: event)
        try model.mountTestEditor(NSTextView(), to: event.meetingID)
        try await model.changeCards { database, _ in
            try database.execute(sql: "DELETE FROM meetings WHERE id = ?", arguments: [event.meetingID.uuidString])
        }
        let result = try await model.appendNotes(event.meetingID, text: "Agent")
        XCTAssertEqual(result, .noSuchMeeting)
        XCTAssertEqual(try model.body(for: event.meetingID), "")
    }
}

private final class AppendResolutionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private let entered: XCTestExpectation
    let release = DispatchSemaphore(value: 0)
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func hold() {
        lock.lock(); pending = true; lock.unlock()
        entered.fulfill()
        _ = release.wait(timeout: .now() + 3)
        lock.lock(); pending = false; lock.unlock()
    }
    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return pending }
}
