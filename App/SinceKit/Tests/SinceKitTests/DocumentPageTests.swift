import XCTest
import AppKit
import SwiftUI
import GRDB
@testable import MeetKit

/// The document page model and its interface contracts.
@MainActor final class DocumentPageTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")

    private func meeting(_ db: MeetDatabase, _ key: String, title: String? = nil, offset: TimeInterval = -7200) throws -> CalendarEvent {
        let event = meetingEvent(key, now.addingTimeInterval(offset), title: title)
        try AgentSummaryTests().seed(db, event: event)
        return event
    }
    private func recording(_ db: MeetDatabase, _ key: String, at date: Date) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: "Recording \(key)", start: date, duration: 60), transcript: "transcript"))
    }
    private func model(_ db: MeetDatabase) -> MeetModel {
        MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86400)),
                  timeZone: .gmt, now: { self.now })
    }
    /// Mounts the document like DocumentScreen's NotesTabContent does, with a bare editor.
    @discardableResult
    private func mountEditor(_ notes: NotesModel, document: UUID) throws -> (NSTextView, UUID) {
        let owner = UUID(), editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        editor.allowsUndo = true
        try notes.mountPage(owner: owner, id: document, kind: .document)
        let page = try XCTUnwrap(notes.page)
        XCTAssertTrue(try notes.attach(editor, owner: owner, id: document, document: page.document))
        editor.isEditable = true
        return (editor, page.document)
    }
    private func noteBody(_ db: MeetDatabase, _ id: UUID) throws -> String? {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) }
    }
    private func noteBodyCount(_ db: MeetDatabase) throws -> Int {
        try db.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM noteBodies") ?? 0 }
    }
    private func settle(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: Model

    func testNewDocumentCreatesUntitledOnTheMeetingAndOpensItWithTheCaretInTheTitle() async throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "new", title: "Встреча Quarry")
        let model = model(db)
        model.selectedID = event.meetingID
        model.createDocument()
        let page = try XCTUnwrap(model.documentPage)
        XCTAssertEqual(page.context, event.meetingID)
        XCTAssertEqual(model.renamingDocumentID, page.id, "New document… puts the caret in the title")
        XCTAssertEqual(model.documentTitleDraft, "")
        let stored = try XCTUnwrap(db.document(page.id))
        XCTAssertEqual(stored.title, ""); XCTAssertEqual(stored.displayTitle, "Untitled")
        XCTAssertEqual(stored.meetings, [event.meetingID])
        model.documentTitleDraft = "Reflection"
        model.finishDocumentTitleEditing()
        XCTAssertEqual(try db.document(page.id)?.title, "Reflection")
        XCTAssertEqual(try db.document(page.id)?.revision, 1, "The title never changes revision")
        XCTAssertNil(model.renamingDocumentID)
        // Back to the meeting through the breadcrumb: the chip is first in Resources.
        model.closeDocument()
        XCTAssertNil(model.documentPage); XCTAssertEqual(model.selectedID, event.meetingID)
        try await settle { model.selectedDocuments.count == 1 }
        XCTAssertEqual(model.selectedDocuments.map(\.title), ["Reflection"])
    }

    func testCreatingOnALiveCalendarMeetingStoresItThroughTheLinksPath() throws {
        let db = try MeetDatabase(url: nil)
        let live = MeetMeeting(event: meetingEvent("live", now.addingTimeInterval(3600), title: "Live sync"))
        XCTAssertThrowsError(try db.createDocument(meeting: live.id.uuidString), "Without the event the meeting is unknown")
        let created = try db.createDocument(meeting: live.id.uuidString, materializing: live, timeZone: .gmt)
        XCTAssertEqual(created.meetings, [live.id])
        XCTAssertEqual(try db.writer.read { try String.fetchOne($0, sql: "SELECT title FROM meetings WHERE id = ?", arguments: [live.id.uuidString]) }, "Live sync")
        // A stored meeting is not written twice.
        XCTAssertEqual(try db.createDocument(meeting: live.id.uuidString, materializing: live, timeZone: .gmt).meetings, [live.id])
    }

    func testAutosaveIsUpdateOnlyAndADeletedDocumentIsNeverResurrected() async throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "update")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Prep")
        let notes = db.notesModel
        let (editor, _) = try mountEditor(notes, document: document.id)
        XCTAssertNil(notes.cardID, "While a document is open the Notes owner is empty")
        XCTAssertEqual(notes.documentID, document.id)
        editor.insertText("- спросить про сроки", replacementRange: NSRange(location: 0, length: 0))
        try notes.flush()
        let saved = try XCTUnwrap(db.document(document.id))
        XCTAssertEqual(saved.body, "- спросить про сроки"); XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(try noteBodyCount(db), 0, "Notes stay untouched")

        try db.deleteDocument(document.id)
        editor.insertText(" и цену", replacementRange: editor.selectedRange())
        XCTAssertNoThrow(try notes.flush(), "A deleted document is not an error to the owner")
        XCTAssertNil(try db.document(document.id), "UPDATE only: the row is not recreated")
        XCTAssertEqual(notes.page?.state, .deleted, "The page says the document was deleted")
        XCTAssertNil(notes.documentID)
    }

    func testAgentNotesAppendToTheContextMeetingGoesToItsNotesNotTheOpenDocument() async throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "append")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Prep", body: "Owner text")
        let model = model(db)
        model.selectedID = event.meetingID
        model.openDocument(document.id)
        let notes = try XCTUnwrap(model.notesModel)
        let (editor, _) = try mountEditor(notes, document: document.id)
        let result = try await notes.appendNotes(event.meetingID, text: "Agent line")
        XCTAssertEqual(result, .added)
        XCTAssertEqual(try noteBody(db, event.meetingID), "Agent line")
        XCTAssertEqual(editor.string, "Owner text")
        XCTAssertEqual(try db.document(document.id)?.body, "Owner text")
        XCTAssertEqual(try db.document(document.id)?.revision, 1)
    }

    func testAttachingARecordingMovesTheContextWithoutRemountingTheEditor() async throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "attach", title: "Weekly")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Prep")
        let model = model(db)
        model.selectedID = event.meetingID
        model.openDocument(document.id)
        let notes = try XCTUnwrap(model.notesModel)
        let (editor, token) = try mountEditor(notes, document: document.id)
        editor.insertText("typed before attach", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        let note = try recording(db, "attach", at: event.start)
        try await db.link(noteID: note.id, to: event)
        try await settle { model.documentPage?.context == note.id }
        XCTAssertEqual(model.documentPage?.id, document.id)
        XCTAssertEqual(model.documentPage?.context, note.id, "The breadcrumb follows the meeting onto its recording")
        XCTAssertEqual(model.selectedID, note.id)
        XCTAssertEqual(notes.page?.document, token, "Same native document: no remount")
        XCTAssertTrue(notes.isAttached(to: editor, owner: try XCTUnwrap(notes.page?.owner), id: document.id, document: token))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0), "Caret stays")
        XCTAssertTrue(editor.undoManager?.canUndo ?? true, "Undo history stays")
        XCTAssertEqual(try db.document(document.id)?.body, "typed before attach", "The change flushed the pending text")
        XCTAssertEqual(try db.document(document.id)?.meetings, [note.id])
    }

    func testLosingTheContextMeetingMovesTheBreadcrumbToTheFirstRemainingMeeting() async throws {
        let db = try MeetDatabase(url: nil)
        let first = try meeting(db, "first", title: "Встреча Quarry"), second = try meeting(db, "second", title: "Меню и напитки с Анной", offset: -3600)
        let document = try db.createDocument(meeting: first.meetingID.uuidString, title: "Prep")
        try db.attachDocument(document.id, toMeeting: second.meetingID.uuidString)
        let model = model(db)
        model.selectedID = first.meetingID
        model.openDocument(document.id)
        let notes = try XCTUnwrap(model.notesModel)
        let (_, token) = try mountEditor(notes, document: document.id)
        // Like the agent's removeMeetings later: the link goes, the document lives.
        try db.detachDocument(document.id, fromCard: first.meetingID)
        try await settle { model.documentPage?.context == second.meetingID }
        XCTAssertEqual(model.documentPage?.context, second.meetingID)
        XCTAssertEqual(model.selectedID, second.meetingID)
        XCTAssertEqual(notes.page?.document, token)
    }

    func testNavigationClosesTheDocumentWithASaveLikeNotes() throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "close")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Prep")
        let model = model(db)
        model.selectedID = event.meetingID
        model.openDocument(document.id)
        let (editor, _) = try mountEditor(try XCTUnwrap(model.notesModel), document: document.id)
        editor.insertText("unsaved", replacementRange: NSRange(location: 0, length: 0))
        model.selectedID = nil
        XCTAssertNil(model.documentPage)
        XCTAssertNil(model.notesModel?.page)
        XCTAssertEqual(try db.document(document.id)?.body, "unsaved")
    }

    func testCopyTakesTheEditorTextIncludingUnsavedEditsAndIsOffWhenEmpty() throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "copy")
        let document = try db.createDocument(meeting: event.meetingID.uuidString)
        let model = model(db)
        model.selectedID = event.meetingID
        model.openDocument(document.id)
        let (editor, _) = try mountEditor(try XCTUnwrap(model.notesModel), document: document.id)
        XCTAssertFalse(model.documentCopy.isAvailable, "D1b: Copy is disabled for an empty document")
        editor.insertText("## Вопросы\n- сроки", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.documentCopy.text, "## Вопросы\n- сроки")
        var copied: String?
        model.documentCopy.perform(feedback: SummaryCopyFeedback(), write: { copied = $0 })
        XCTAssertEqual(copied, "## Вопросы\n- сроки")
    }

    func testIconPickerChoicesAndResetStoreTheDocumentIcon() throws {
        let db = try MeetDatabase(url: nil), event = try meeting(db, "icon")
        let document = try db.createDocument(meeting: event.meetingID.uuidString, title: "Prep")
        let model = model(db)
        model.selectedID = event.meetingID
        model.openDocument(document.id)
        XCTAssertEqual(MeetDocumentIcon(try XCTUnwrap(model.currentDocument)).pickerValue, "lucide:file-text:gray", "Default: gray document")
        XCTAssertTrue(model.setDocumentIcon(.recolorLucide(.green, ownerID: document.id)))
        XCTAssertEqual(try db.document(document.id)?.icon, "lucide:file-text")
        XCTAssertEqual(try db.document(document.id)?.iconColor, "green")
        XCTAssertTrue(model.setDocumentIcon(.emoji("📝")))
        XCTAssertEqual(try db.document(document.id)?.icon, "emoji:📝")
        XCTAssertTrue(model.setDocumentIcon(.clear))
        XCTAssertNil(try db.document(document.id)?.icon)
        XCTAssertEqual(try db.document(document.id)?.revision, 1)
    }

    // MARK: Two initial states prepared by the storage layer

    private func seriesFixture() async throws -> (MeetDatabase, MeetModel, MeetNote, CalendarEvent, MeetDocument) {
        let db = try MeetDatabase(url: nil)
        let first = try meeting(db, "series-1", title: "Встреча Quarry"), second = try meeting(db, "series-2", title: "Меню и напитки с Анной", offset: 86400)
        let prep = try db.createDocument(meeting: first.meetingID.uuidString, title: "Prep: Встреча Quarry")
        try db.attachDocument(prep.id, toMeeting: second.meetingID.uuidString)
        let note = try recording(db, "series", at: first.start)
        try await db.link(noteID: note.id, to: first)
        let model = model(db)
        model.selectedID = note.id
        try await settle { model.selectedDocuments.count == 1 }
        return (db, model, note, second, try XCTUnwrap(db.document(prep.id)))
    }

    func testRemoveFromTheRecordingKeepsTheChipOnTheSecondMeeting() async throws {
        let (db, model, note, second, prep) = try await seriesFixture()
        XCTAssertEqual(Set(prep.meetings), [second.meetingID, note.id], "Prep is on the recording and the second meeting")
        XCTAssertEqual(MeetDocumentMenu(document: prep, open: {}, remove: {}, delete: {}).items.map(\.title),
                       ["Open", "Remove from meeting", "Delete document…"])
        await model.removeDocumentFromMeeting(prep)
        try await settle { model.selectedDocuments.isEmpty }
        XCTAssertTrue(model.selectedDocuments.isEmpty, "The chip leaves the recording")
        XCTAssertEqual(try db.document(prep.id)?.meetings, [second.meetingID])
        XCTAssertEqual(try db.documents(forCard: second.meetingID).map(\.id), [prep.id], "…and stays on the second meeting")
        let single = try XCTUnwrap(db.document(prep.id))
        XCTAssertEqual(MeetDocumentMenu(document: single, open: {}, remove: {}, delete: {}).items.map(\.title),
                       ["Open", "Delete document…"], "Remove from meeting only for a shared document")
    }

    func testDeleteAsksWithTheCountAndListOfMeetingsAndRemovesItEverywhere() async throws {
        let (db, model, _, second, prep) = try await seriesFixture()
        model.requestDocumentDeletion(prep)
        XCTAssertEqual(model.pendingDocumentDeletion?.id, prep.id)
        let titles = model.documentMeetingTitles(prep)
        XCTAssertEqual(Set(titles), ["Встреча Quarry", "Меню и напитки с Анной"])
        let message = MeetDocumentDeleteDialog.message(meetings: titles)
        XCTAssertTrue(message.hasPrefix("It’s attached to 2 meetings: "), message)
        XCTAssertTrue(message.hasSuffix("It will be removed from both."), message)
        model.cancelDocumentDeletion()
        XCTAssertNotNil(try db.document(prep.id), "Cancel keeps it")
        model.requestDocumentDeletion(prep)
        await model.confirmDocumentDeletion()
        XCTAssertNil(model.pendingDocumentDeletion)
        XCTAssertNil(try db.document(prep.id))
        try await settle { model.selectedDocuments.isEmpty }
        XCTAssertTrue(model.selectedDocuments.isEmpty)
        XCTAssertTrue(try db.documents(forCard: second.meetingID).isEmpty)
    }

    // MARK: Interface

    func testDeleteMessagesNameEveryMeeting() {
        XCTAssertEqual(MeetDocumentDeleteDialog.message(meetings: ["Встреча Quarry", "Меню и напитки с Анной"]),
                       "It’s attached to 2 meetings: Встреча Quarry and Меню и напитки с Анной. It will be removed from both.")
        XCTAssertEqual(MeetDocumentDeleteDialog.message(meetings: ["Встреча Quarry"]), "It will be removed from Встреча Quarry. This can’t be undone.")
        XCTAssertEqual(MeetDocumentDeleteDialog.message(meetings: ["A", "B", "C"]),
                       "It’s attached to 3 meetings: A, B and C. It will be removed from all of them.")
    }

    func testAddResourceMenuOffersNewDocumentAndAddLinkWithShortcuts() {
        var created = false, linked = false
        let items = MeetAddResourceButton.menuItems(newDocument: { created = true }, addLink: { linked = true })
        XCTAssertEqual(items.map(\.title), ["New document…", "Add link…"])
        XCTAssertEqual(items.map(\.shortcut), ["⌘D", "⌘L"])
        items.forEach { $0.perform() }
        XCTAssertTrue(created); XCTAssertTrue(linked)
    }

    func testDocumentChipsComeFirstInTheResourcesRowWithTheirTitles() throws {
        let documents = MeetComponentSamples.documentSamples
        XCTAssertTrue(documents.contains { $0.id == "Documents/row-normal" })
        let helper = NoteLinksUITests()
        let first = UUID(), second = UUID()
        let prep = MeetDocument(id: first, title: "Prep: Встреча Quarry", body: "", icon: "lucide:file-text", iconColor: "green", revision: 1,
                                createdAt: "", updatedAt: "", meetings: [UUID(), UUID()])
        let untitled = MeetDocument(id: second, title: "", body: "", icon: nil, iconColor: nil, revision: 1, createdAt: "", updatedAt: "", meetings: [UUID()])
        for scheme in [ColorScheme.dark, .light] {
            let row = MeetNoteLinksRow(links: MeetComponentSamples.linkSamples, documents: [prep, untitled])
                .frame(width: 805).environment(\.meetNativeControls, false)
            let text = try helper.renderedText(row)
            XCTAssertTrue(text.contains("Prep: Встреча Quarry")); XCTAssertTrue(text.contains("Untitled"))
            let frames = try helper.measure(row, scheme: scheme)
            let chip = try XCTUnwrap(frames["note-document-\(first)"])
            let link = try XCTUnwrap(frames["note-link-\(MeetComponentSamples.linkSamples[0].id)"])
            XCTAssertLessThan(chip.minX, link.minX); XCTAssertEqual(chip.minY, link.minY)
            XCTAssertEqual(chip.height, MeetSize.controlSm)
            XCTAssertLessThan(try XCTUnwrap(frames["note-document-\(second)"]).minX, link.minX)
        }
        let empty = MeetNoteLinksRow().frame(width: 700).environment(\.meetNativeControls, false)
        XCTAssertTrue(try helper.renderedText(empty).contains("Add resource"))
    }
}
