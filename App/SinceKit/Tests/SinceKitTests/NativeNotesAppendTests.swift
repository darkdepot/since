import XCTest
import AppKit
import GRDB
@testable import MarkdownEngine
@testable import SinceKit

@MainActor final class NativeNotesAppendTests: XCTestCase {
    private func note(_ db: AppDatabase) throws -> NoteRecord {
        try XCTUnwrap(db.save(recording: syntheticRecord(UUID().uuidString, "2026-11-03T08:00:00"), transcript: "original"))
    }
    func testAppendPreservesMiddleAndEndSelectionsAndTypingContinuesAtTheSameUTF16Offset() async throws {
        for range in [NSRange(location: 8, length: 0), NSRange(location: 16, length: 0), NSRange(location: 3, length: 5)] {
            let db = try AppDatabase(url: nil), model = db.notesModel, note = try note(db)
            let original = "😀 Owner русский"
            XCTAssertEqual((original as NSString).length, 16)
            let (window, editor) = try await NotesEditorTests().mount(model, id: note.id, text: original)
            defer { window.close() }
            window.makeFirstResponder(editor); editor.setSelectedRange(range)
            let result = try await model.appendNotes(note.id, text: "- Agent block")
            XCTAssertEqual(result, .added)
            XCTAssertEqual(editor.string, original + "\n\n- Agent block")
            XCTAssertEqual(editor.selectedRange(), range)
            editor.insertText("X", replacementRange: editor.selectedRange())
            let expected = (original as NSString).replacingCharacters(in: range, with: "X") + "\n\n- Agent block"
            XCTAssertEqual(editor.string, expected)
            try model.closeEditor()
            XCTAssertEqual(try model.body(for: note.id), expected)
        }
    }
    /// An append to another card is stored off the main thread. The main actor stays
    /// free meanwhile, and a page of that card mounted during the write reads the block.
    func testAppendToAnotherCardRunsOffTheMainThreadAndAPageMountedMeanwhileReadsIt() async throws {
        let db = try AppDatabase(url: nil), model = db.notesModel, other = try note(db)
        try model.setBody("Owner", for: other.id)
        // Hold the writer so the append has to wait for it.
        let release = DispatchSemaphore(value: 0), held = DispatchSemaphore(value: 0)
        let blocker = Task.detached { try db.writer.write { _ in held.signal(); release.wait() } }
        held.wait()
        let append = Task { try await model.appendNotes(other.id, text: "Agent") }
        for _ in 0..<5 { await Task.yield() }
        // The main actor runs while the write waits: the owner opens that card.
        try model.mountPage(owner: UUID(), id: other.id)
        XCTAssertEqual(model.page?.state, .loading, "no page reads the body before the block is stored")
        release.signal()
        try await blocker.value
        let result = try await append.value
        XCTAssertEqual(result, .added)
        XCTAssertEqual(model.page?.editorText, "Owner\n\nAgent")
        XCTAssertEqual(try model.body(for: other.id), "Owner\n\nAgent")
    }
    func testAgentBlockSurvivesEveryUndoAndOnlyOwnerEditsAfterItCanBeUndoneAndRedone() async throws {
        let db = try AppDatabase(url: nil), model = db.notesModel, note = try note(db)
        let (window, editor) = try await NotesEditorTests().mount(model, id: note.id, text: "Owner")
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.insertText(" before", replacementRange: NSRange(location: 5, length: 0))
        editor.breakUndoCoalescing()
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        _ = try await model.appendNotes(note.id, text: "Agent")
        XCTAssertFalse(undo.canUndo, "History before the block is intentionally cleared under PRD R5")
        let baseline = "Owner before\n\nAgent"
        editor.insertText(" after", replacementRange: NSRange(location: 5, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertEqual(editor.string, "Owner after before\n\nAgent")
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(editor.string, baseline)
        XCTAssertTrue(undo.canRedo); undo.redo()
        XCTAssertEqual(editor.string, "Owner after before\n\nAgent")
        undo.undo()
        while undo.canUndo { undo.undo(); XCTAssertTrue(editor.string.hasSuffix("\n\nAgent")) }
        try model.closeEditor()
        XCTAssertEqual(try model.body(for: note.id), baseline)
    }
    func testRealMarkedInputWaitsForTimerAndDoesNotContinueTheOwnersList() async throws {
        let db = try AppDatabase(url: nil), model = db.notesModel, note = try note(db)
        let (window, editor) = try await NotesEditorTests().mount(model, id: note.id, text: "- Owner ")
        defer { window.close() }
        window.makeFirstResponder(editor)
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 8, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let first = try await model.appendNotes(note.id, text: "First")
        let repeated = try await model.appendNotes(note.id, text: " First ")
        let second = try await model.appendNotes(note.id, text: "Second")
        XCTAssertEqual(first, .added); XCTAssertEqual(repeated, .alreadyAdded); XCTAssertEqual(second, .added)
        XCTAssertTrue(editor.hasMarkedText()); XCTAssertEqual(editor.string, "- Owner に")
        editor.insertText("日本", replacementRange: editor.markedRange())
        let selection = editor.selectedRange()
        for _ in 0..<60 where !editor.string.hasSuffix("Second") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(editor.string, "- Owner 日本\n\nFirst\n\nSecond")
        XCTAssertEqual(editor.selectedRange(), selection)
        try model.flush()
        XCTAssertEqual(try model.body(for: note.id), editor.string)
    }
    func testTenKilobyteAppendAndFollowingKeypressDoNotReprocessWholeNote() async throws {
        let db = try AppDatabase(url: nil), model = db.notesModel, note = try note(db)
        let existing = "Owner\n\n" + String(repeating: "Existing context line.\n", count: 200)
        let text = String(repeating: "Notes and decisions.\n", count: 500)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(text.utf8.count, 10_500)
        let (window, editor) = try await NotesEditorTests().mount(model, id: note.id, text: existing)
        defer { window.close() }
        let storage = try XCTUnwrap(editor.textStorage)
        let coordinator = try XCTUnwrap(editor.delegate as? NativeTextViewCoordinator)
        window.makeFirstResponder(editor); editor.setSelectedRange(NSRange(location: 2, length: 0))

        let canary = NSAttributedString.Key("SinceTestUntouchedParagraphCanary")
        let existingLength = storage.length
        let prefixCanaryIndex = existingLength / 2
        storage.addAttribute(canary, value: true, range: NSRange(location: prefixCanaryIndex, length: 1))
        XCTAssertEqual(storage.attribute(canary, at: prefixCanaryIndex, effectiveRange: nil) as? Bool, true)

        var edits: [(mask: NSTextStorageEditActions, range: NSRange, delta: Int)] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: storage,
            queue: nil
        ) { notification in
            MainActor.assumeIsolated {
                guard let edited = notification.object as? NSTextStorage else { return }
                edits.append((edited.editedMask, edited.editedRange, edited.changeInLength))
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let result = try await model.appendNotes(note.id, text: text)
        window.contentView?.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(result, .added)
        let appendCharEdits = edits.filter { $0.mask.contains(.editedCharacters) }
        XCTAssertEqual(appendCharEdits.count, 1, "Appending must perform one tail edit rather than rebuilding the note")
        let expectedTailLength = ("\n\n" + trimmedText as NSString).length
        XCTAssertEqual(appendCharEdits.first?.range, NSRange(location: existingLength, length: expectedTailLength))
        XCTAssertEqual(appendCharEdits.first?.delta, expectedTailLength)
        XCTAssertEqual(
            storage.attribute(canary, at: prefixCanaryIndex, effectiveRange: nil) as? Bool,
            true,
            "Appending at the end must not restyle or rebuild untouched existing paragraphs"
        )
        #if DEBUG
        XCTAssertEqual(coordinator.debugLastEditWasTrusted, true, "Appending must stay on the incremental edit path")
        #endif

        let tailCanaryIndex = existingLength + expectedTailLength / 2
        storage.addAttribute(canary, value: true, range: NSRange(location: tailCanaryIndex, length: 1))
        XCTAssertEqual(storage.attribute(canary, at: tailCanaryIndex, effectiveRange: nil) as? Bool, true)
        edits.removeAll()

        editor.insertText("x", replacementRange: editor.selectedRange())
        window.contentView?.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let keyCharEdits = edits.filter { $0.mask.contains(.editedCharacters) }
        XCTAssertEqual(keyCharEdits.count, 1)
        XCTAssertEqual(keyCharEdits.first?.range, NSRange(location: 2, length: 1))
        XCTAssertEqual(keyCharEdits.first?.delta, 1)
        let keyAttrEdits = edits.filter { $0.mask.contains(.editedAttributes) }
        XCTAssertFalse(keyAttrEdits.isEmpty)
        for edit in keyAttrEdits {
            XCTAssertLessThan(
                NSMaxRange(edit.range),
                prefixCanaryIndex,
                "Keypress after 10 KB append must restyle only the edited area, not the whole note"
            )
        }
        XCTAssertEqual(
            storage.attribute(canary, at: prefixCanaryIndex + 1, effectiveRange: nil) as? Bool,
            true,
            "Keypress after append must leave untouched existing paragraphs intact"
        )
        XCTAssertEqual(
            storage.attribute(canary, at: tailCanaryIndex + 1, effectiveRange: nil) as? Bool,
            true,
            "Keypress after append must leave the untouched 10 KB appended tail intact"
        )
        #if DEBUG
        XCTAssertEqual(coordinator.debugLastEditWasTrusted, true, "Keypress after append must stay on the incremental edit path")
        #endif
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
        XCTAssertTrue(editor.string.hasPrefix("Owxner\n\n"))
        XCTAssertTrue(editor.string.hasSuffix(trimmedText))
    }
}
