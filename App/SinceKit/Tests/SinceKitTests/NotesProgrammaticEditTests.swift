import XCTest
import SwiftUI
import AppKit
import GRDB
@testable import MarkdownEngine
@testable import MeetKit

/// Agent replacements in the real Notes engine NSTextView, in a
/// window with the Meet theme, next to the owner's native input and undo.
@MainActor final class NotesProgrammaticEditTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
    private let action = "Agent edit"

    private func note(_ db: MeetDatabase) throws -> MeetNote {
        try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "original"))
    }
    /// Mounts the stored body without overwriting it (NotesEditorTests.mount writes it first).
    private func open(_ model: NotesModel, id: UUID) async throws -> (NSWindow, NSTextView) {
        _ = NSApplication.shared
        let owner = UUID(); try model.mountPage(owner: owner, id: id)
        let page = try XCTUnwrap(model.page)
        let host = NSHostingView(rootView: NotesEditor(model: model, owner: owner, id: page.id, document: page.document,
                                                       text: try XCTUnwrap(page.editorText)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: [.titled],
                               backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            if model.cardID == id, let editor = NotesEditorTests().findEditor(host) {
                window.makeFirstResponder(editor)
                return (window, editor)
            }
        }
        XCTFail("NotesEditor must attach its real engine NSTextView")
        return (window, try XCTUnwrap(NotesEditorTests().findEditor(host)))
    }
    private func mount(_ db: MeetDatabase, text: String) async throws -> (MeetNote, NSWindow, NSTextView) {
        let note = try note(db)
        try db.notesModel.setBody(text, for: note.id)
        let (window, editor) = try await open(db.notesModel, id: note.id)
        XCTAssertEqual(editor.string, text)
        return (note, window, editor)
    }
    private func type(_ text: String, in editor: NSTextView) {
        for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
    }
    private func range(of needle: String, in editor: NSTextView) -> NSRange {
        (editor.string as NSString).range(of: needle)
    }
    private func storedBody(_ db: MeetDatabase, _ id: UUID) throws -> String {
        try db.writer.read { try String.fetchOne($0, sql: "SELECT body FROM noteBodies WHERE id = ?", arguments: [id.uuidString]) ?? "" }
    }
    private func assertRefused(_ expected: NotesEditorEditRefusal, file: StaticString = #filePath, line: UInt = #line,
                               _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) { XCTAssertEqual($0 as? NotesEditorEditRefusal, expected, file: file, line: line) }
    }

    func testReplacementRightAfterOwnerTypingIsItsOwnUndoStepAndOwnerHistorySurvives() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (note, window, editor) = try await mount(db, text: "Alpha beta gamma")
        defer { window.close() }
        try XCTUnwrap(editor as? NativeTextView).typingUndoTime = { 0 }
        let undo = try XCTUnwrap(editor.undoManager)
        try await Task.sleep(for: .milliseconds(20))
        undo.removeAllActions()
        editor.setSelectedRange(NSRange(location: 16, length: 0))
        type(" delta", in: editor)
        let typed = "Alpha beta gamma delta"
        XCTAssertEqual(editor.string, typed)
        let target = [MarkdownTextReplacement(range: range(of: "beta", in: editor), replacement: "BETA")]
        // Same event as the keystrokes: joining their undo group would make one
        // Cmd+Z remove both, so the synchronous part refuses without changes.
        XCTAssertGreaterThan(undo.groupingLevel, 0)
        assertRefused(.engine(.undoGroupOpen)) { try model.applyEditorReplacements(note.id, target, expectedText: typed, actionName: action) }
        XCTAssertEqual(editor.string, typed)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 22, length: 0))
        try await model.waitForEditorInputPause(note.id)
        try model.validateEditorReplacements(note.id, target, expectedText: typed)
        try model.applyEditorReplacements(note.id, target, expectedText: typed, actionName: action)
        let edited = "Alpha BETA gamma delta"
        XCTAssertEqual(editor.string, edited)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 22, length: 0))
        XCTAssertEqual(undo.undoActionName, action)
        XCTAssertTrue(model.isDirty)
        // Owner keeps typing at the mapped caret.
        // The next keystroke is a later event; AppKit closes the agent's event group first.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(undo.groupingLevel, 0)
        type("!", in: editor)
        XCTAssertEqual(editor.string, edited + "!")
        try await Task.sleep(for: .milliseconds(20))
        undo.undo(); XCTAssertEqual(editor.string, edited)
        undo.undo(); XCTAssertEqual(editor.string, typed, "First Cmd+Z after the owner's keystroke removes only the agent edit")
        undo.undo(); XCTAssertEqual(editor.string, "Alpha beta gamma", "Next Cmd+Z removes the owner's typing")
        XCTAssertFalse(undo.canUndo)
        undo.redo(); XCTAssertEqual(editor.string, typed)
        undo.redo(); XCTAssertEqual(editor.string, edited)
        undo.redo(); XCTAssertEqual(editor.string, edited + "!")
        try model.closeEditor()
        XCTAssertEqual(try storedBody(db, note.id), edited + "!")
    }

    func testSeveralReplacementsApplyAsOneUndoStep() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let original = "# План 😀\n\n- первый\n- second item\n\nEnd"
        let (note, window, editor) = try await mount(db, text: original)
        defer { window.close() }
        let undo = try XCTUnwrap(editor.undoManager)
        try await Task.sleep(for: .milliseconds(20))
        undo.removeAllActions()
        let edits = [
            MarkdownTextReplacement(range: range(of: "End", in: editor), replacement: "Конец 🎉"),
            MarkdownTextReplacement(range: range(of: "План", in: editor), replacement: "Plan"),
            MarkdownTextReplacement(range: NSRange(location: range(of: "- second", in: editor).location, length: 0), replacement: "- inserted\n"),
            MarkdownTextReplacement(range: range(of: "первый", in: editor), replacement: "")
        ]
        try await model.waitForEditorInputPause(note.id)
        try model.applyEditorReplacements(note.id, edits, expectedText: original, actionName: action)
        let edited = "# Plan 😀\n\n- \n- inserted\n- second item\n\nКонец 🎉"
        XCTAssertEqual(editor.string, edited)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(undo.undoActionName, action)
        undo.undo(); XCTAssertEqual(editor.string, original)
        XCTAssertFalse(undo.canUndo, "All replacements form exactly one undo step")
        undo.redo(); XCTAssertEqual(editor.string, edited)
        try model.closeEditor()
        XCTAssertEqual(try storedBody(db, note.id), edited)
    }

    func testCaretBeforeAfterAndInsideReplacedText() async throws {
        let original = "one two three"
        // "two" (4..<7) becomes "2222" (+1).
        let cases: [(NSRange, NSRange)] = [
            (NSRange(location: 2, length: 0), NSRange(location: 2, length: 0)),   // before
            (NSRange(location: 4, length: 0), NSRange(location: 4, length: 0)),   // at the start: not after
            (NSRange(location: 7, length: 0), NSRange(location: 8, length: 0)),   // right after: shifts
            (NSRange(location: 11, length: 0), NSRange(location: 12, length: 0)), // later: shifts
            (NSRange(location: 5, length: 0), NSRange(location: 8, length: 0)),   // inside: end of piece
            (NSRange(location: 5, length: 5), NSRange(location: 8, length: 3)),   // selection from inside
            (NSRange(location: 0, length: 13), NSRange(location: 0, length: 14))  // selection covering it
        ]
        for (selection, expected) in cases {
            let db = try MeetDatabase(url: nil), model = db.notesModel
            let (note, window, editor) = try await mount(db, text: original)
            defer { window.close() }
            editor.setSelectedRange(selection)
            try await model.waitForEditorInputPause(note.id)
            try model.applyEditorReplacements(note.id, [MarkdownTextReplacement(range: NSRange(location: 4, length: 3), replacement: "2222")],
                                              expectedText: original, actionName: action)
            XCTAssertEqual(editor.string, "one 2222 three")
            XCTAssertEqual(editor.selectedRange(), expected, "selection \(selection)")
            try model.closeEditor()
        }
    }

    func testReplacementInsideTableUndoesAndRendersTable() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let original = "Intro\n\n| Name | Owner |\n| --- | --- |\n| Docs | Robin |\n| Prep | Agent |\n\nAfter"
        let (note, window, editor) = try await mount(db, text: original)
        defer { window.close() }
        editor.setSelectedRange(NSRange(location: (original as NSString).length, length: 0))
        let undo = try XCTUnwrap(editor.undoManager)
        try await Task.sleep(for: .milliseconds(20))
        undo.removeAllActions()
        try await model.waitForEditorInputPause(note.id)
        try model.applyEditorReplacements(note.id, [MarkdownTextReplacement(range: range(of: "Agent", in: editor), replacement: "Claude Code")],
                                          expectedText: original, actionName: action)
        let edited = original.replacingOccurrences(of: "Agent", with: "Claude Code")
        XCTAssertEqual(editor.string, edited)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: (edited as NSString).length, length: 0))
        let layout = try XCTUnwrap(editor.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        undo.undo(); XCTAssertEqual(editor.string, original)
        undo.redo(); XCTAssertEqual(editor.string, edited)
        layout.ensureLayout(for: layout.documentRange)
        try model.closeEditor()
        XCTAssertEqual(try storedBody(db, note.id), edited)
    }

    func testRefusalsLeaveTextSelectionAndUndoUnchanged() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let original = "😀 one two"
        let (note, window, editor) = try await mount(db, text: original)
        defer { window.close() }
        let undo = try XCTUnwrap(editor.undoManager)
        try await Task.sleep(for: .milliseconds(20))
        type("!", in: editor)
        try await model.waitForEditorInputPause(note.id)
        let text = editor.string, selection = NSRange(location: 4, length: 2)
        editor.setSelectedRange(selection)
        let canUndo = undo.canUndo
        let good = MarkdownTextReplacement(range: NSRange(location: 3, length: 3), replacement: "ONE")
        let cases: [(NotesEditorEditRefusal, [MarkdownTextReplacement], String)] = [
            (.engine(.textChanged), [good], original),
            (.engine(.noReplacements), [], text),
            (.engine(.invalidRange(NSRange(location: 1, length: 1))), [MarkdownTextReplacement(range: NSRange(location: 1, length: 1), replacement: "x")], text),
            (.engine(.invalidRange(NSRange(location: 9, length: 5))), [good, MarkdownTextReplacement(range: NSRange(location: 9, length: 5), replacement: "x")], text),
            (.engine(.overlappingRanges(NSRange(location: 3, length: 3), NSRange(location: 5, length: 2))),
             [good, MarkdownTextReplacement(range: NSRange(location: 5, length: 2), replacement: "x")], text),
            (.engine(.overlappingRanges(NSRange(location: 7, length: 0), NSRange(location: 7, length: 3))),
             [MarkdownTextReplacement(range: NSRange(location: 7, length: 3), replacement: "x"), MarkdownTextReplacement(range: NSRange(location: 7, length: 0), replacement: "y")], text)
        ]
        for (refusal, edits, expected) in cases {
            assertRefused(refusal) { try model.validateEditorReplacements(note.id, edits, expectedText: expected) }
            assertRefused(refusal) { try model.applyEditorReplacements(note.id, edits, expectedText: expected, actionName: action) }
            XCTAssertEqual(editor.string, text); XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(undo.canUndo, canUndo); XCTAssertNotEqual(undo.undoActionName, action)
        }
        assertRefused(.editorUnavailable) { try model.applyEditorReplacements(UUID(), [good], expectedText: text, actionName: action) }
        try model.closeEditor()
        assertRefused(.editorUnavailable) { try model.applyEditorReplacements(note.id, [good], expectedText: text, actionName: action) }
        XCTAssertEqual(try storedBody(db, note.id), text)
    }

    func testWaitsForIMECompositionThenAppliesAgainstCommittedText() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (note, window, editor) = try await mount(db, text: "Owner ")
        defer { window.close() }
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let edit = [MarkdownTextReplacement(range: NSRange(location: 0, length: 5), replacement: "Host")]
        assertRefused(.engine(.markedText)) { try model.validateEditorReplacements(note.id, edit, expectedText: editor.string) }
        assertRefused(.engine(.markedText)) { try model.applyEditorReplacements(note.id, edit, expectedText: editor.string, actionName: action) }
        XCTAssertEqual(editor.string, "Owner に")
        let started = ContinuousClock.now
        let wait = Task { @MainActor in try await model.waitForEditorInputPause(note.id) }
        try await Task.sleep(for: .milliseconds(150))
        editor.insertText("日本", replacementRange: editor.markedRange())
        XCTAssertFalse(editor.hasMarkedText())
        try await wait.value
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(150))
        let committed = editor.string
        XCTAssertEqual(committed, "Owner 日本")
        let selection = editor.selectedRange()
        assertRefused(.engine(.textChanged)) { try model.applyEditorReplacements(note.id, edit, expectedText: "Owner に", actionName: action) }
        try model.applyEditorReplacements(note.id, edit, expectedText: committed, actionName: action)
        XCTAssertEqual(editor.string, "Host 日本")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: selection.location - 1, length: 0))
        try model.closeEditor()
        XCTAssertEqual(try storedBody(db, note.id), "Host 日本")
    }

    func testCompositionTimeoutRefusesWithoutChanges() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (note, window, editor) = try await mount(db, text: "Owner ")
        defer { window.close() }
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        let started = ContinuousClock.now
        do {
            try await model.waitForEditorInputPause(note.id, timeout: 0.3)
            XCTFail("A composition that outlasts the timeout must refuse")
        } catch { XCTAssertEqual(error as? NotesEditorEditRefusal, .ownerComposing) }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "Owner に")
        XCTAssertEqual(editor.markedRange(), NSRange(location: 6, length: 1))
        editor.insertText("日本", replacementRange: editor.markedRange())
        try model.closeEditor()
        XCTAssertEqual(try storedBody(db, note.id), "Owner 日本")
    }

    func testLeavingThePageWhileWaitingRefusesAndLeavesTheNoteAlone() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let (note, window, editor) = try await mount(db, text: "Owner ")
        defer { window.close() }
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        let wait = Task { @MainActor in try await model.waitForEditorInputPause(note.id) }
        try await Task.sleep(for: .milliseconds(100))
        let other = try self.note(db)
        try model.mountPage(owner: UUID(), id: other.id) // navigation flushes and detaches the old editor
        do { try await wait.value; XCTFail("Leaving the page must refuse") }
        catch { XCTAssertEqual(error as? NotesEditorEditRefusal, .pageChanged) }
        assertRefused(.editorUnavailable) {
            try model.applyEditorReplacements(note.id, [MarkdownTextReplacement(range: NSRange(location: 0, length: 5), replacement: "Host")],
                                              expectedText: "Owner ", actionName: action)
        }
        XCTAssertTrue(try storedBody(db, note.id).hasPrefix("Owner "), "Only the owner's own text was flushed on navigation")
        XCTAssertEqual(editor.string, "Owner に")
        try model.closeEditor()
    }

    func testAutosaveAfterReplacementPersistsAndReopenedPageShowsIt() async throws {
        let db = try MeetDatabase(url: nil), model = db.notesModel
        let original = "Prep\n\n- question one\n- question two"
        let (note, window, editor) = try await mount(db, text: original)
        try await model.waitForEditorInputPause(note.id)
        try model.applyEditorReplacements(note.id, [MarkdownTextReplacement(range: range(of: "question two", in: editor), replacement: "Ask about pricing")],
                                          expectedText: original, actionName: action)
        let edited = "Prep\n\n- question one\n- Ask about pricing"
        XCTAssertTrue(model.isDirty)
        model.autosave()
        for _ in 0..<100 where model.isDirty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isDirty, "The autosave completion marks the editor clean")
        XCTAssertEqual(try storedBody(db, note.id), edited)
        // The page is not dirty, so closing writes nothing: reopening reads the autosaved row.
        try model.closeEditor()
        window.close()
        let (reopenedWindow, reopened) = try await open(model, id: note.id)
        defer { reopenedWindow.close() }
        XCTAssertEqual(reopened.string, edited)
        try model.closeEditor()
    }
}
