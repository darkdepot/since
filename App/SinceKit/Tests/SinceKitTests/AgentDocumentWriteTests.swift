import XCTest
import SwiftUI
import AppKit
import GRDB
import Darwin
@testable import MarkdownEngine
@testable import MeetKit

/// save_document through the helper, the socket and the app, including
/// the open document in the real Notes engine editor.
@MainActor final class AgentDocumentWriteTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
    private let now = calendarDate("2026-11-18T08:00:00Z")

    /// Disables wall-clock autosave timers so open-document tests control
    /// exactly when unsaved input becomes a stored revision.
    private func controlledNotesModel(in db: MeetDatabase) -> NotesModel {
        let model = NotesModel(database: db, now: Date.init) { _, _ in {} }
        db.notesModel = model
        return model
    }

    private struct Rig {
        let db: MeetDatabase
        let server: MeetMCPServer
        let socket: AgentSocketServer
        let directory: URL
        func stop() { socket.stop(); try? FileManager.default.removeItem(at: directory) }
    }
    private func rig(_ db: MeetDatabase, events: [CalendarEvent] = []) throws -> Rig {
        let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource(events),
            preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dw-" + UUID().uuidString.prefix(8))
        let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { try await app.respond($0) }
        return Rig(db: db, server: MeetMCPServer(database: db, now: { self.now }, timeZone: .gmt, socketDirectory: directory),
                   socket: socket, directory: directory)
    }
    private func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        let server = rig.server
        return try await Task.detached { try server.call(name, args) }.value
    }
    private func save(_ rig: Rig, _ args: [String: Any]) async throws -> [String: Any] { try await call(rig, "save_document", args) }
    private func assertCode(_ code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Any) async {
        do { _ = try await body(); XCTFail("Expected \(code)", file: file, line: line) }
        catch { XCTAssertEqual(AgentChannel.failure(error)["code"] as? String, code, error.localizedDescription, file: file, line: line) }
    }
    private func recording(_ db: MeetDatabase, _ key: String, title: String) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: PlaudRecording(id: key, name: title, start: now.addingTimeInterval(-3600), duration: 60), transcript: "t"))
    }
    /// Mounts the document in the real engine editor, as DocumentScreen does.
    private func open(_ model: NotesModel, document id: UUID) async throws -> (NSWindow, NSTextView) {
        _ = NSApplication.shared
        let owner = UUID(); try model.mountPage(owner: owner, id: id, kind: .document)
        let page = try XCTUnwrap(model.page)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: page.id, document: page.document,
                                                       text: try XCTUnwrap(page.editorText)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            if model.documentID == id, let editor = NotesEditorTests().findEditor(host) {
                window.makeFirstResponder(editor)
                return (window, editor)
            }
        }
        XCTFail("NotesEditor must attach its real engine NSTextView")
        return (window, try XCTUnwrap(NotesEditorTests().findEditor(host)))
    }
    private func type(_ text: String, in editor: NSTextView) {
        for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
    }

    // MARK: Create, edit, meetings

    func testCreateOnStoredAndLiveMeetingsThenEditWholeAndInPieces() async throws {
        let db = try MeetDatabase(url: nil, profileColor: { .teal })
        let stored = try recording(db, "stored", title: "Weekly sync")
        let live = meetingEvent("live-doc", now.addingTimeInterval(3600), title: "Planning live")
        let rig = try rig(db, events: [live]); defer { rig.stop() }

        let created = try await save(rig, ["meeting": "weekly SYNC", "title": " Prep ", "content": "# План\n- спросить про сроки", "icon": "file-text", "iconColor": "indigo"])
        XCTAssertEqual(created["created"] as? Bool, true)
        XCTAssertEqual(created["title"] as? String, "Prep")
        XCTAssertEqual(created["revision"] as? Int, 1)
        XCTAssertEqual(created["icon"] as? String, "file-text"); XCTAssertEqual(created["iconColor"] as? String, "indigo")
        XCTAssertEqual((created["meetings"] as? [[String: Any]])?.map { $0["id"] as? String }, [stored.id.uuidString])
        let id = try XCTUnwrap(created["id"] as? String)

        let onLive = try await save(rig, ["meeting": live.meetingID.uuidString, "title": "Live agenda"])
        XCTAssertEqual((onLive["meetings"] as? [[String: Any]])?.first?["id"] as? String, live.meetingID.uuidString)
        XCTAssertEqual(try db.meetingSnapshot().meetings.map(\.id), [live.meetingID], "The live event is stored like update_meeting does")

        // The Linear-style example: revision 1 -> 2.
        let patched = try await save(rig, ["id": id, "revision": 1, "patch": [["op": "replace", "old_string": "- спросить про сроки",
                                                                               "new_string": "- спросить про сроки\n- спросить про лимиты"]]])
        XCTAssertEqual(patched["revision"] as? Int, 2); XCTAssertEqual(patched["created"] as? Bool, false)
        XCTAssertEqual(try db.document(UUID(uuidString: id)!)?.body, "# План\n- спросить про сроки\n- спросить про лимиты")
        XCTAssertEqual(try db.documentVersion(UUID(uuidString: id)!, revision: 1), "# План\n- спросить про сроки")

        let whole = try await save(rig, ["id": id, "revision": 2, "content": "Новый текст", "title": "Prep v2", "icon": "🧭"])
        XCTAssertEqual(whole["revision"] as? Int, 3); XCTAssertEqual(whole["title"] as? String, "Prep v2")
        XCTAssertEqual(whole["icon"] as? String, "🧭"); XCTAssertNil(whole["iconColor"])
        // Title, icon and links never change revision; the same content changes nothing.
        let renamed = try await save(rig, ["id": id, "title": "Final", "icon": ""])
        XCTAssertEqual(renamed["revision"] as? Int, 3); XCTAssertNil(renamed["icon"])
        let same = try await save(rig, ["id": id, "revision": 3, "content": "Новый текст"])
        XCTAssertEqual(same["revision"] as? Int, 3)

        let read = try await call(rig, "get_document", ["id": id])
        XCTAssertEqual(read["content"] as? String, "Новый текст"); XCTAssertEqual(read["title"] as? String, "Final")
    }

    func testAddAndRemoveMeetingsIncludingLiveAndNeverTheLast() async throws {
        let db = try MeetDatabase(url: nil)
        let first = try recording(db, "first", title: "First"), second = try recording(db, "second", title: "Second")
        let live = meetingEvent("live-add", now.addingTimeInterval(7200), title: "Later")
        let rig = try rig(db, events: [live]); defer { rig.stop() }
        let document = try db.createDocument(meeting: first.id.uuidString, title: "Shared", body: "body")
        let added = try await save(rig, ["id": document.id.uuidString, "addMeetings": ["Second", live.meetingID.uuidString, "First"]])
        XCTAssertEqual((added["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String },
                       [first.id.uuidString, second.id.uuidString, live.meetingID.uuidString])
        XCTAssertEqual((added["meetings"] as? [[String: Any]])?[1]["title"] as? String, "Second")
        XCTAssertEqual(added["revision"] as? Int, 1)
        let removed = try await save(rig, ["id": document.id.uuidString, "removeMeetings": [first.id.uuidString, "Later"]])
        XCTAssertEqual((removed["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [second.id.uuidString])
        await assertCode("last_meeting") { try await self.save(rig, ["id": document.id.uuidString, "removeMeetings": ["Second"]]) }
        XCTAssertEqual(try db.document(document.id)?.meetings, [second.id], "A refusal changes nothing")
        // Adding and removing in one call: the result counts, not the order of keys.
        let swapped = try await save(rig, ["id": document.id.uuidString, "addMeetings": ["First"], "removeMeetings": ["Second"]])
        XCTAssertEqual((swapped["meetings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [first.id.uuidString])
    }

    func testEveryContractErrorLeavesTheDocumentUnchanged() async throws {
        let db = try MeetDatabase(url: nil)
        let note = try recording(db, "errors", title: "Errors")
        let rig = try rig(db); defer { rig.stop() }
        let document = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: "one\ntwo\ntwo")
        let id = document.id.uuidString
        await assertCode("document_not_found") { try await self.save(rig, ["id": UUID().uuidString, "title": "x"]) }
        await assertCode("ambiguous") { try await self.save(rig, ["id": id, "revision": 1, "patch": [["op": "replace", "old_string": "two", "new_string": "2"]]]) }
        await assertCode("not_found") { try await self.save(rig, ["id": id, "revision": 1, "patch": [["op": "append", "text": "!"], ["op": "insert_after", "anchor": "zz", "text": "x"]]]) }
        await assertCode("invalid_request") { try await self.save(rig, ["id": id, "revision": 2, "content": "future"]) }
        try db.saveDocumentBody(document.id, body: "one!\ntwo\ntwo", at: now)
        await assertCode("conflict") { try await self.save(rig, ["id": id, "revision": 1, "content": "stale whole"]) }
        await assertCode("conflict") { try await self.save(rig, ["id": id, "revision": 1, "patch": [["op": "replace", "old_string": "one", "new_string": "1"]]]) }
        // The version is gone once it is older than an hour (pruned on the next save).
        try db.saveDocumentBody(document.id, body: "one!\ntwo\ntwo\nthree", at: Date().addingTimeInterval(2 * 3600))
        await assertCode("stale") { try await self.save(rig, ["id": id, "revision": 1, "patch": [["op": "append", "text": "x"]]]) }
        let stored = try XCTUnwrap(db.document(document.id))
        XCTAssertEqual(stored.body, "one!\ntwo\ntwo\nthree"); XCTAssertEqual(stored.revision, 3)
        // A patch on revision 2 still applies prepend/append and untouched lines.
        let ok = try await save(rig, ["id": id, "revision": 2, "patch": [["op": "prepend", "text": "# Title\n"]]])
        XCTAssertEqual(ok["revision"] as? Int, 4)
        XCTAssertEqual(try db.document(document.id)?.body, "# Title\none!\ntwo\ntwo\nthree")
        // Invalid input is rejected by the helper before the socket.
        await assertCode("invalid_request") { try await self.save(rig, ["id": id, "content": "x"]) }
    }

    func testLostAcknowledgementsReturnOutcomeUnknownWithCheckInstructionsAndNeverRetry() async throws {
        for mode in ["create", "edit"] {
            let db = try MeetDatabase(url: nil), note = try recording(db, "unknown-\(mode)", title: "Unknown")
            let document = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: "text")
            let app = AgentMeetingService(database: db, calendars: CalendarModel(source: MeetingTestSource([]),
                preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now)))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("du-" + UUID().uuidString.prefix(8))
            defer { try? FileManager.default.removeItem(at: directory) }
            var writes = 0
            let socket = try AgentSocketServer(lease: AgentInstanceLock(directory: directory)) { request in
                let response = try await app.respond(request)
                guard request["operation"] as? String == "save_document" else { return response }
                await MainActor.run { writes += 1 }
                return ["ok": true] // committed, acknowledgement malformed
            }
            defer { socket.stop() }
            let client = AgentSocketClient(directory: directory, expectedPeerUID: getuid(), responseTimeoutSeconds: 2)
            let args: [String: Any] = mode == "create" ? ["meeting": note.id.uuidString, "title": "Agent doc", "content": "Body"]
                : ["id": document.id.uuidString, "revision": 1, "content": "New text"]
            do { _ = try await Task.detached { try client.saveDocument(args) }.value; XCTFail("No outcome_unknown") }
            catch let error as AgentChannelError {
                XCTAssertEqual(error.code, "outcome_unknown")
                XCTAssertTrue(error.message.contains(mode == "create" ? "list_documents" : "get_document"), error.message)
                if mode == "create" { XCTAssertTrue(error.message.contains("createdAt is not earlier than 20"), error.message) }
            }
            XCTAssertEqual(writes, 1, "The helper never retries a write")
            if mode == "create" {
                let rows = try MeetMCPServer(database: db).call("list_documents", ["meeting": note.id.uuidString])["documents"] as? [[String: Any]]
                XCTAssertEqual(rows?.filter { $0["title"] as? String == "Agent doc" }.count, 1, "Checking finds the created document once")
            } else {
                XCTAssertEqual(try db.document(document.id)?.body, "New text")
            }
        }
    }

    func testRemovingTheOpenDocumentsContextMeetingMovesTheBreadcrumb() async throws {
        let db = try MeetDatabase(url: nil)
        let first = meetingEvent("ctx-first", now.addingTimeInterval(-7200), title: "First meeting")
        let second = meetingEvent("ctx-second", now.addingTimeInterval(-3600), title: "Second meeting")
        try AgentSummaryTests().seed(db, event: first); try AgentSummaryTests().seed(db, event: second)
        let rig = try rig(db); defer { rig.stop() }
        let document = try db.createDocument(meeting: first.meetingID.uuidString, title: "Prep")
        let model = MeetModel(source: ImportSource([[]]), database: db, preferences: MemoryFeedPreferences(now.addingTimeInterval(-30 * 86400)),
                              timeZone: .gmt, now: { self.now })
        model.selectedID = first.meetingID
        model.openDocument(document.id)
        _ = try await save(rig, ["id": document.id.uuidString, "addMeetings": [second.meetingID.uuidString]])
        _ = try await save(rig, ["id": document.id.uuidString, "removeMeetings": [first.meetingID.uuidString]])
        for _ in 0..<200 where model.documentPage?.context != second.meetingID { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.documentPage?.context, second.meetingID, "The breadcrumb moves to the first remaining meeting")
        XCTAssertEqual(model.documentPage?.id, document.id)
    }

    // MARK: The open document

    func testPatchInTheOpenDocumentKeepsCaretIsOneUndoStepAndMarksSaved() async throws {
        let db = try MeetDatabase(url: nil), model = controlledNotesModel(in: db)
        let note = try recording(db, "open", title: "Open")
        let rig = try rig(db); defer { rig.stop() }
        let document = try db.createDocument(meeting: note.id.uuidString, title: "Prep", body: "# Prep\n- question one\n- question two")
        let (window, editor) = try await open(model, document: document.id)
        defer { window.close() }
        try XCTUnwrap(editor as? NativeTextView).typingUndoTime = { 0 }
        let undo = try XCTUnwrap(editor.undoManager)
        try await Task.sleep(for: .milliseconds(20)); undo.removeAllActions()
        // The owner types at the end without saving: revision is still 1 in the agent's read.
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        type("\nowner", in: editor) // the editor continues the list: "- owner"
        let typed = editor.string
        try await Task.sleep(for: .milliseconds(20))
        let saved = try await save(rig, ["id": document.id.uuidString, "revision": 1, "patch": [
            ["op": "replace", "old_string": "question one", "new_string": "Ask about pricing"],
            ["op": "insert_after", "anchor": "# Prep", "text": " (agent)"]]])
        XCTAssertEqual(typed, "# Prep\n- question one\n- question two\n- owner")
        let edited = "# Prep (agent)\n- Ask about pricing\n- question two\n- owner"
        XCTAssertEqual(saved["revision"] as? Int, 3, "Owner's unsaved text became revision 2, the agent edit revision 3")
        XCTAssertEqual(editor.string, edited)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: (edited as NSString).length, length: 0), "The caret stays after the owner's text")
        XCTAssertFalse(model.isDirty, "The editor is marked saved at the new revision")
        XCTAssertEqual(try db.document(document.id)?.body, edited)
        XCTAssertEqual(try db.documentVersion(document.id, revision: 2), typed)
        XCTAssertEqual(undo.undoActionName, NotesModel.agentEditActionName)
        try await Task.sleep(for: .milliseconds(20))
        undo.undo(); XCTAssertEqual(editor.string, typed, "One Cmd+Z removes the whole agent edit")
        undo.undo(); XCTAssertEqual(editor.string, "# Prep\n- question one\n- question two", "The next removes the owner's typing")
        undo.redo(); undo.redo(); XCTAssertEqual(editor.string, edited)
        undo.undo()
        try model.flush()
        XCTAssertEqual(try db.document(document.id)?.body, typed, "Undo is an ordinary owner edit and saves")
        try model.closeEditor()
    }

    func testTwoCommandsInARowAndNotesAppendWhileTheDocumentIsOpen() async throws {
        let db = try MeetDatabase(url: nil), model = controlledNotesModel(in: db)
        let note = try recording(db, "twice", title: "Twice")
        let rig = try rig(db); defer { rig.stop() }
        let document = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: "a\nb")
        let (window, editor) = try await open(model, document: document.id)
        defer { window.close() }
        async let first = save(rig, ["id": document.id.uuidString, "revision": 1, "patch": [["op": "append", "text": "\nfirst"]]])
        async let second = save(rig, ["id": document.id.uuidString, "revision": 1, "patch": [["op": "prepend", "text": "second\n"]]])
        async let notes = call(rig, "save_notes", ["meeting": note.id.uuidString, "text": "Notes line"])
        let revisions = Set(try await [first["revision"] as? Int, second["revision"] as? Int])
        XCTAssertEqual(revisions, [2, 3], "Commands run strictly one after another")
        _ = try await notes
        XCTAssertEqual(editor.string, "second\na\nb\nfirst")
        XCTAssertEqual(try db.document(document.id)?.body, "second\na\nb\nfirst")
        XCTAssertEqual(try db.notesModel.body(for: note.id), "Notes line", "Notes go to the meeting's Notes, not the open document")
        try model.closeEditor()
    }

    func testCommandWaitsForIMEAndRefusesWithEditingAfterTheTimeout() async throws {
        let db = try MeetDatabase(url: nil), model = controlledNotesModel(in: db)
        let note = try recording(db, "ime", title: "IME")
        let rig = try rig(db); defer { rig.stop() }
        let document = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: "Owner\n")
        let (window, editor) = try await open(model, document: document.id)
        defer { window.close() }
        // The owner composes on the second line; the agent edits the first.
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        let pending = Task { try await self.save(rig, ["id": document.id.uuidString, "revision": 1, "patch": [["op": "replace", "old_string": "Owner", "new_string": "Host"]]]) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(editor.string, "Owner\nに", "Nothing changes during the composition")
        editor.insertText("日本", replacementRange: editor.markedRange())
        let saved = try await pending.value
        XCTAssertEqual(saved["revision"] as? Int, 3, "The committed composition is saved first (2), then the agent edit (3)")
        XCTAssertEqual(editor.string, "Host\n日本")
        XCTAssertEqual(try db.document(document.id)?.body, "Host\n日本")

        model.agentInputPauseTimeout = 0.3
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 7, length: 0))
        await assertCode("editing") { try await self.save(rig, ["id": document.id.uuidString, "revision": 3, "content": "Replaced"]) }
        XCTAssertEqual(try db.document(document.id)?.body, "Host\n日本"); XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("x", replacementRange: editor.markedRange())
        try model.closeEditor()
    }

    func testDocumentDeletedDuringTheWaitReturnsNotFoundAndEngineRefusalAfterCommitReloads() async throws {
        let db = try MeetDatabase(url: nil), model = controlledNotesModel(in: db)
        let note = try recording(db, "delete", title: "Delete")
        let rig = try rig(db); defer { rig.stop() }
        let doomed = try db.createDocument(meeting: note.id.uuidString, title: "Doomed", body: "Owner ")
        var (window, editor) = try await open(model, document: doomed.id)
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        let pending = Task { try await self.save(rig, ["id": doomed.id.uuidString, "revision": 1, "content": "Agent"]) }
        try await Task.sleep(for: .milliseconds(150))
        try db.deleteDocument(doomed.id)
        editor.insertText("x", replacementRange: editor.markedRange())
        await assertCode("document_not_found") { try await pending.value }
        XCTAssertNil(try db.document(doomed.id), "A deleted document is never recreated")
        XCTAssertEqual(model.page?.state, .deleted)
        window.close()

        let document = try db.createDocument(meeting: note.id.uuidString, title: "Doc", body: "one two")
        (window, editor) = try await open(model, document: document.id)
        defer { window.close() }
        let undo = try XCTUnwrap(editor.undoManager)
        type("!", in: editor)
        try await Task.sleep(for: .milliseconds(20))
        model.afterAgentDocumentCommit = { editor.isEditable = false }
        let saved = try await save(rig, ["id": document.id.uuidString, "revision": 2, "patch": [["op": "replace", "old_string": "two", "new_string": "2"]]])
        model.afterAgentDocumentCommit = nil
        XCTAssertEqual(saved["revision"] as? Int, 3)
        XCTAssertEqual(try db.document(document.id)?.body, "one 2!")
        XCTAssertEqual(model.page?.state, .ready("one 2!"), "The page re-reads the committed text")
        XCTAssertFalse(undo.canUndo, "This document's undo history is reset")
        try model.closeEditor()
    }
}
