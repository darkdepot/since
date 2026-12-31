import XCTest
import AppKit
import GRDB
@testable import SinceKit

@MainActor final class HeaderEditingTests: XCTestCase {
    private let now = calendarDate("2026-11-14T08:00:00Z")
    private func fixture() throws -> (AppDatabase, AppModel, NoteRecord) {
        let db = try AppDatabase(url: nil, profileColor: { .teal })
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "header", name: "Plaud original", start: now.addingTimeInterval(-7200), duration: 60), transcript: "Text"))
        let model = AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), now: { self.now })
        model.selectedID = note.id
        return (db, model, note)
    }
    private func card(_ db: AppDatabase, _ id: UUID) throws -> NoteFeedItem {
        try MeetingCardResolver(snapshot: db.meetingSnapshot()).resolve(id.uuidString)
    }
    private func sequence(_ db: AppDatabase) throws -> Int64 {
        try db.writer.read { try XCTUnwrap(Int64.fetchOne($0, sql: "SELECT value FROM writeCounter")) }
    }
    private func dirtyBodyFixture() throws -> (AppDatabase, AppModel, NoteRecord, NotesModel, NSTextView) {
        let db = try AppDatabase(url: nil, profileColor: { .teal })
        let notes = NotesModel(database: db, now: { self.now }, schedule: { _, _ in {} })
        db.notesModel = notes
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "flush-regression", name: "Plaud original", start: now.addingTimeInterval(-7200), duration: 60), transcript: "Text"))
        let model = AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-86400)), now: { self.now })
        model.selectedID = note.id
        let editor = NSTextView()
        try notes.mountTestEditor(editor, to: note.id)
        editor.insertText("Pending Notes body", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(notes.isDirty)
        return (db, model, note, notes, editor)
    }
    private func storedBody(_ db: AppDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    func testFailedDescriptionSaveDoesNotOpenTitleEditor() async throws {
        let (db, model, note) = try fixture()
        model.beginDescriptionEditing(); model.descriptionDraft = "Keep description draft"
        let before = try sequence(db)
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_description_switch BEFORE UPDATE OF description ON noteProfiles BEGIN SELECT RAISE(ABORT, 'description refused'); END") }

        model.beginRenaming()
        XCTAssertNil(model.renamingNoteID, "A failed description save must not mount a second editor")
        XCTAssertEqual(model.editingDescriptionID, note.id)
        XCTAssertEqual(model.descriptionDraft, "Keep description draft")
        XCTAssertNotNil(model.descriptionError)
        XCTAssertEqual(try sequence(db), before)
        XCTAssertNil(try card(db, note.id).description)
        XCTAssertEqual(try card(db, note.id).title, "Plaud original")

        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_description_switch") }
        model.retryDescription()
        XCTAssertNil(model.editingDescriptionID); XCTAssertNil(model.descriptionError)
        XCTAssertEqual(try card(db, note.id).description, "Keep description draft")
        XCTAssertEqual(try sequence(db), before + 1)
        model.beginRenaming()
        XCTAssertEqual(model.renamingNoteID, note.id); XCTAssertNil(model.editingDescriptionID)
        XCTAssertEqual(model.titleDraft, "Plaud original")
        model.titleDraft = "Next title"; model.saveTitle()
        XCTAssertEqual(try card(db, note.id).title, "Next title")
        XCTAssertEqual(try card(db, note.id).description, "Keep description draft")
        XCTAssertEqual(try sequence(db), before + 2)
    }
    func testFailedTitleSaveDoesNotOpenDescriptionEditor() async throws {
        let (db, model, note) = try fixture()
        model.beginRenaming(); model.titleDraft = "Keep title draft"
        let before = try sequence(db)
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_title_switch BEFORE INSERT ON noteTitles BEGIN SELECT RAISE(ABORT, 'title refused'); END") }

        model.beginDescriptionEditing()
        XCTAssertNil(model.editingDescriptionID, "A failed title save must not mount a second editor")
        XCTAssertEqual(model.renamingNoteID, note.id)
        XCTAssertEqual(model.titleDraft, "Keep title draft")
        XCTAssertNotNil(model.renameError)
        XCTAssertEqual(try sequence(db), before)
        XCTAssertEqual(try card(db, note.id).title, "Plaud original")
        XCTAssertNil(try card(db, note.id).description)

        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_title_switch") }
        model.retryTitle()
        XCTAssertNil(model.renamingNoteID); XCTAssertNil(model.renameError)
        XCTAssertEqual(try card(db, note.id).title, "Keep title draft")
        XCTAssertEqual(try sequence(db), before + 1)
        model.beginDescriptionEditing()
        XCTAssertEqual(model.editingDescriptionID, note.id); XCTAssertNil(model.renamingNoteID)
        XCTAssertEqual(model.descriptionDraft, "")
        model.descriptionDraft = "Next description"; model.finishDescriptionEditing()
        XCTAssertEqual(try card(db, note.id).description, "Next description")
        XCTAssertEqual(try card(db, note.id).title, "Keep title draft")
        XCTAssertEqual(try sequence(db), before + 2)
    }
    func testHeaderFailureStillFlushesDirtyNotesAndOtherBuffersOnTerminationAndCancelsLink() async throws {
        let (db, model, note, notes, editor) = try dirtyBodyFixture()
        model.beginDescriptionEditing(); model.descriptionDraft = "Keep failed header"
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_header_flush BEFORE UPDATE OF description ON noteProfiles BEGIN SELECT RAISE(ABORT, 'header refused'); END") }
        var laterBufferAttempts = 0
        let token = notes.onFlush { laterBufferAttempts += 1 }
        defer { notes.removeFlushSubscriber(token) }
        XCTAssertThrowsError(try notes.flush()) { XCTAssertTrue($0 is DatabaseError) }
        XCTAssertEqual(try storedBody(db, note.id), "Pending Notes body")
        XCTAssertFalse(notes.isDirty)
        XCTAssertEqual(laterBufferAttempts, 1, "A rejected header must not starve another buffer")
        XCTAssertEqual(model.descriptionDraft, "Keep failed header"); XCTAssertNotNil(model.descriptionError)

        editor.insertText(" before termination", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(try storedBody(db, note.id), "Pending Notes body before termination")
        XCTAssertFalse(notes.isDirty)
        XCTAssertEqual(laterBufferAttempts, 2)
        XCTAssertEqual(model.descriptionDraft, "Keep failed header")
        do { try await db.link(noteID: note.id, to: meetingEvent("flush-refused-link", note.date)); XCTFail("Header failure must still cancel the identity transaction") } catch { XCTAssertTrue(error is DatabaseError) }
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(laterBufferAttempts, 3)
        XCTAssertEqual(try storedBody(db, note.id), "Pending Notes body before termination")
    }
    func testBodyFailureRetainsDirtyNotesButStillSavesHeaderAndThrows() async throws {
        let (db, model, note, notes, _) = try dirtyBodyFixture()
        model.beginDescriptionEditing(); model.descriptionDraft = "Independently saved header"
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_body_flush BEFORE INSERT ON noteBodies BEGIN SELECT RAISE(ABORT, 'body refused'); END") }
        XCTAssertThrowsError(try notes.flush()) { XCTAssertTrue($0 is DatabaseError) }
        XCTAssertEqual(try card(db, note.id).description, "Independently saved header")
        XCTAssertEqual(model.descriptionDraft, "Independently saved header"); XCTAssertNil(model.descriptionError)
        XCTAssertNil(try storedBody(db, note.id)); XCTAssertTrue(notes.isDirty)
        XCTAssertEqual(notes.buffer, "Pending Notes body"); XCTAssertNotNil(notes.error)
        let afterHeader = try sequence(db)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_body_flush") }
        try notes.flush()
        XCTAssertEqual(try storedBody(db, note.id), "Pending Notes body")
        XCTAssertFalse(notes.isDirty); XCTAssertNil(notes.error)
        XCTAssertEqual(try sequence(db), afterHeader, "Already saved header must not be written again")
    }
    func testInvalidTitleSaveAndRetryKeepTheSameEnglishFieldError() throws {
        let (db, model, note) = try fixture()
        model.beginRenaming(); model.titleDraft = "Two\nlines"
        let before = try sequence(db)
        model.saveTitle()
        let expected = "Title must be a single line of 200 characters or fewer."
        XCTAssertEqual(model.renameError, expected)
        model.retryTitle()
        XCTAssertEqual(model.renameError, expected)
        XCTAssertEqual(model.titleDraft, "Two\nlines"); XCTAssertEqual(model.renamingNoteID, note.id)
        XCTAssertEqual(try sequence(db), before)
        XCTAssertEqual(try card(db, note.id).title, "Plaud original")
    }
    func testEnteringAndLeavingLongImportedTitleDoesNotTruncateOrWrite() throws {
        let db = try AppDatabase(url: nil)
        let original = String(repeating: "Long title ", count: 25)
        let note = try XCTUnwrap(db.save(recording: PlaudRecording(id: "long-imported", name: original, start: now, duration: 60), transcript: "Text"))
        let model = AppModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now), now: { self.now })
        model.selectedID = note.id; model.beginRenaming()
        XCTAssertEqual(model.titleDraft, original)
        let before = try sequence(db)
        model.finishTitleEditing()
        XCTAssertEqual(try sequence(db), before)
        XCTAssertEqual(try card(db, note.id).title, original)
        XCTAssertEqual(DSInPlaceTextView.Coordinator.singleLine(String(repeating: "😀", count: 201)).count, 201, "Normalization must never silently truncate input")
        XCTAssertEqual(DSInPlaceTextView.Coordinator.singleLine("First\nsecond"), "First second")
    }
    func testFocusedTitleSurvivesAgentAndUntouchedExitNeverWritesBack() async throws {
        let (db, model, note) = try fixture()
        model.beginRenaming()
        try db.updateCard(note.id, title: "Agent title", description: "Agent description")
        await model.waitForNotes { $0.first?.manualTitle == "Agent title" }
        XCTAssertEqual(model.titleDraft, "Plaud original")
        let before = try sequence(db)
        model.finishTitleEditing()
        XCTAssertEqual(try sequence(db), before)
        XCTAssertEqual(try card(db, note.id).title, "Agent title")
        model.beginRenaming(); model.titleDraft = "Owner title"; model.saveTitle()
        XCTAssertEqual(try card(db, note.id).title, "Owner title")
        XCTAssertEqual(try card(db, note.id).description, "Agent description")
    }
    func testFocusedDescriptionIgnoresAgentAndOnlyChangedFieldIsSaved() async throws {
        let (db, model, note) = try fixture()
        model.beginDescriptionEditing()
        try db.updateCard(note.id, title: "Agent", description: "External")
        await model.waitForNotes { $0.first?.manualTitle == "Agent" }
        XCTAssertEqual(model.descriptionDraft, "")
        let before = try sequence(db)
        model.finishDescriptionEditing()
        XCTAssertEqual(try sequence(db), before)
        model.beginDescriptionEditing(); model.descriptionDraft = "Owner description"
        model.finishDescriptionEditing()
        XCTAssertEqual(try card(db, note.id).title, "Agent")
        XCTAssertEqual(try card(db, note.id).description, "Owner description")
        XCTAssertEqual(try sequence(db), before + 1)
    }
    func testStartingLocalRecordingKeepsDraftOnMeetingOpenedBeforeNextFeedRefresh() async throws {
        let (db, model, other) = try fixture()
        let event = meetingEvent("harbor", other.date)
        let meeting = CalendarMeeting(event: event)
        try db.updateCard(meeting.id, description: "Earlier", materializing: meeting)
        model.selectedID = meeting.id
        for _ in 0..<100 where model.selectedNote == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.selectedNote?.id, meeting.id)
        model.beginDescriptionEditing()
        model.descriptionDraft = "Blue pier"
        let recording = UUID(), destination = RecordingNote.id(recording)
        try await db.beginRecording(recording, for: meeting, at: now)
        try await db.attachRecording(recording)
        for _ in 0..<100 where model.selectedNote?.id != destination { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.selectedID, destination)
        XCTAssertEqual(model.editingDescriptionID, destination)
        XCTAssertEqual(model.descriptionDraft, "Blue pier")
        XCTAssertEqual(try card(db, destination).description, "Blue pier")
        model.descriptionDraft = "Green pier"
        model.finishDescriptionEditing()
        XCTAssertEqual(try card(db, destination).description, "Green pier")
    }

    func testDescriptionFlushesBeforeLinkAndContinuesEditingOnRecording() async throws {
        let (db, model, note) = try fixture()
        let event = meetingEvent("header-link", note.date)
        try db.updateCard(event.meetingID, description: "Earlier", materializing: CalendarMeeting(event: event))
        // Force the observation to include the empty meeting card before selecting it.
        for _ in 0..<50 where !model.feedItems.contains(where: { $0.id == event.meetingID }) { await Task.yield() }
        model.selectedID = event.meetingID
        XCTAssertNotNil(model.selectedNote)
        model.beginDescriptionEditing(); model.descriptionDraft = "Draft before link"
        try await db.attach(noteID: note.id, to: event.meetingID)
        for _ in 0..<100 where model.selectedID != note.id { await Task.yield() }
        XCTAssertEqual(try card(db, note.id).description, "Draft before link")
        XCTAssertEqual(model.editingDescriptionID, note.id)
        XCTAssertEqual(model.descriptionDraft, "Draft before link")
        model.descriptionDraft = "Continued on recording"; model.finishDescriptionEditing()
        XCTAssertEqual(try card(db, note.id).description, "Continued on recording")
        XCTAssertNil(try db.meetingSnapshot().profiles[event.meetingID]?.description)
    }
    func testFailedHeaderFlushCancelsIdentityTransactionAndRetainsDraft() async throws {
        let (db, model, note) = try fixture()
        let event = meetingEvent("header-failure", note.date)
        model.beginDescriptionEditing(); model.descriptionDraft = "Keep this draft"
        try await db.writer.write { try $0.execute(sql: "CREATE TRIGGER refuse_header BEFORE UPDATE OF description ON noteProfiles BEGIN SELECT RAISE(ABORT, 'header refused'); END") }
        do { try await db.link(noteID: note.id, to: event); XCTFail("Link must fail before changing cards") } catch { }
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
        XCTAssertEqual(model.descriptionDraft, "Keep this draft")
        XCTAssertEqual(model.editingDescriptionID, note.id)
        XCTAssertNotNil(model.descriptionError)
        try await db.writer.write { try $0.execute(sql: "DROP TRIGGER refuse_header") }
        try await db.link(noteID: note.id, to: event)
        XCTAssertEqual(try card(db, note.id).description, "Keep this draft")
    }
    func testTitleFlushFollowsIdentityAndClearRestoresCalendarOrPlaud() async throws {
        let (db, model, note) = try fixture()
        let event = meetingEvent("header-title", note.date)
        try db.updateCard(event.meetingID, title: "Calendar custom", materializing: CalendarMeeting(event: event))
        for _ in 0..<100 where !model.feedItems.contains(where: { $0.id == event.meetingID }) { await Task.yield() }
        model.selectedID = event.meetingID; model.beginRenaming(); model.titleDraft = "Owner before link"
        try await db.attach(noteID: note.id, to: event.meetingID)
        for _ in 0..<100 where model.selectedID != note.id { await Task.yield() }
        XCTAssertEqual(try card(db, note.id).title, "Owner before link")
        XCTAssertEqual(model.renamingNoteID, note.id)
        model.titleDraft = ""; model.saveTitle()
        XCTAssertEqual(try card(db, note.id).title, event.title)
        let (otherDB, other, otherNote) = try fixture()
        other.beginRenaming(); other.titleDraft = "Custom"; other.saveTitle()
        other.beginRenaming(); other.titleDraft = ""; other.saveTitle()
        XCTAssertEqual(try card(otherDB, otherNote.id).title, "Plaud original")
    }
    func testInvalidFieldAppearsInHeaderAndBlocksMove() async throws {
        let (db, model, note) = try fixture()
        model.beginDescriptionEditing(); model.descriptionDraft = "Two\nlines"
        do { try await db.link(noteID: note.id, to: meetingEvent("invalid", note.date)); XCTFail("invalid-field must abort") } catch { XCTAssertEqual((error as? CardUpdateError)?.code, "invalid_request") }
        XCTAssertEqual(model.descriptionError, "Description must be a single line of 200 characters or fewer.")
        XCTAssertEqual(model.descriptionDraft, "Two\nlines")
        XCTAssertTrue(try db.meetingSnapshot().links.isEmpty)
    }
}
